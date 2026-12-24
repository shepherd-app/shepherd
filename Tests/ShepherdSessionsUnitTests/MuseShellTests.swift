import Foundation
import Testing
import ShepherdRemote
@testable import ShepherdSessions

/// The envelopes are Muse Code 1.5.5's own, recorded from its shell against a fake model.
@Suite("Muse Code shell rows")
struct MuseShellTests {
    static func envelope(_ tail: String) -> String {
        #"{"chunk_id":"exec-1-1","command":"gh pr list","description":"List","# + tail
    }

    static let cases: [(String, String)] = [
        (#""exit_code":0,"terminal_status":"completed","output":"one\ntwo\n","original_output_bytes":8,"truncated":false}"#, "one\ntwo\n"),
        (#""exit_code":3,"terminal_status":"failed","terminal_reason":"process exited with status 3","output":"boom\n","truncated":false}"#,
         "boom\n\nCommand exited with code 3"),
        (#""exit_code":0,"terminal_status":"completed","output":"","truncated":false}"#, "(no output)"),
        (#""exit_code":7,"terminal_status":"failed","output":"","truncated":false}"#, "Command exited with code 7"),
        (#""terminal_status":"timed_out","terminal_reason":"execution timed out after 1000 ms","output":"","truncated":false}"#, "Command timed out"),
        (#""terminal_status":"cancelled","terminal_reason":"terminated by a stop request","output":"a\n","truncated":false}"#, "a\n\nCommand aborted"),
        (#""execution_state":"background_running","session_id":4,"model_guidance":"Don't wait.","output":"b\n","truncated":false}"#,
         "b\n\nCommand is still running in the background"),
        (#""exit_code":0,"terminal_status":"completed","output":"{\"a\": 1, \"output\": 2}\n","truncated":false}"#, "{\"a\": 1, \"output\": 2}\n"),
        (#""exit_code":0,"terminal_status":"completed","output":"<persisted-output>\nOutput too large\nline-1\n...\n</persisted-output>","truncated":true}"#,
         "Output too large\nline-1\n..."),
        // Cut short: inside a word, inside an escape, and after the output.
        (#""exit_code":2,"terminal_status":"failed","output":"row \"q\"\nro"#, "row \"q\"\nro\n\nCommand exited with code 2"),
        (#""exit_code":0,"terminal_status":"completed","output":"row\n\u00"#, "row\n"),
        (#""exit_code":0,"terminal_status":"completed","output":"row","original_output_by"#, "row"),
    ]

    @Test(arguments: cases)
    func theRowShowsTheCommandsOwnOutput(tail: String, shown: String) {
        #expect(MuseShellOutput.text(Self.envelope(tail)) == shown)
    }

    @Test(arguments: ["one\ntwo\n", "tool failed: unified exec session 9 is not live", #"{"a":1}"#,
                      #"{"chunk_id":"x","note":"not a command's"}"#, #"{"chunk_id":"x","comm"#, ""])
    func anythingElsePassesThrough(text: String) {
        #expect(MuseShellOutput.text(text) == nil)
    }

    private func result(tool: String, output: String, status: String, reason: String? = nil,
                        _ bridge: MuseBridge, _ fixture: MuseAdapterTests.Fixture) throws -> [String] {
        // Muse Code gives every item an id of its own.
        var item: MuseFrame = ["kind": "toolCall", "itemId": UUID().uuidString, "tool": tool, "callId": tool, "args": "{}"]
        try bridge.event("item/started", ["item": item])
        item["visibleOutput"] = output
        item["status"] = status
        item["failureReason"] = reason
        try bridge.event("item/completed", ["item": item])
        let end = try #require(fixture.host.dropLast().last?["result"] as? MuseFrame)
        let saved = try #require(fixture.host.last?["message"] as? MuseFrame)
        return [end, saved].compactMap { ($0["content"] as? [MuseFrame])?.first?["text"] as? String }
    }

    @Test func shellCallsAreReadLiveAndSavedAndOtherToolsAreNot() throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        let failed = Self.envelope(#""exit_code":1,"terminal_status":"failed","output":"gh: not logged in\n","truncated":false}"#)
        for tool in ["bash", "bash_input"] {
            let texts = try result(tool: tool, output: failed, status: "failed", reason: "process exited with status 1", bridge, fixture)
            #expect(texts == Array(repeating: "gh: not logged in\n\nCommand exited with code 1", count: 2))
            #expect(nativeExitCode(texts[0]) == 1 && nativeFailureReason(texts[0]) == "gh: not logged in")
        }
        #expect(try result(tool: "mcp__docs__read", output: failed, status: "completed", bridge, fixture) == [failed, failed])
        #expect(try result(tool: "bash", output: "", status: "rejected", reason: "approval aborted", bridge, fixture)
            == ["approval aborted", "approval aborted"])
    }

    /// After a host restart Muse Code 1.5.5 gives each call it lost back as failed, `crash_inferred`.
    @Test(arguments: [
        ("bash", #""execution_state":"background_running","session_id":1,"output":"","truncated":false}"#, "Stopped."),
        ("bash", #""execution_state":"background_running","session_id":1,"output":"built 3\n","truncated":false}"#, "built 3\n"),
        ("monitor", nil, "Stopped."),
    ] as [(String, String?, String)])
    func aCallLostWithItsProcessReadsStoppedNotFailed(tool: String, tail: String?, shown: String) throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        let output = tail.map(Self.envelope) ?? #"{"work_id":"work.v1.monitor","message":"Monitor started"}"#
        try bridge.event("item/completed", ["item": ["kind": "toolCall", "itemId": "i", "tool": tool, "callId": "c", "args": "{}",
                                                    "status": "failed", "reason": "crash_inferred", "visibleOutput": output] as MuseFrame])
        #expect(!fixture.host.contains { $0["type"] as? String == "tool_execution_end" }, "no red live row")
        let saved = try #require(fixture.host.last?["message"] as? MuseFrame)
        #expect(saved["stopReason"] as? String == "aborted", "an aborted call reads stopped")
        #expect((saved["content"] as? [MuseFrame])?.first?["text"] as? String == shown)
    }

    @Test func aTranscriptSavedWithTheEnvelopeReadsAsOutput() throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        let saved = Self.envelope(#""exit_code":1,"terminal_status":"failed","output":"boom\n","truncated":false}"#)
            + "\nprocess exited with status 1"
        for tool in ["bash", "read"] {
            try bridge.history.append(["role": "toolResult", "toolName": tool, "toolCallId": tool, "isError": true,
                                       "content": [["type": "text", "text": saved]]])
        }
        let messages = try #require(try bridge.history.page([:])["messages"] as? [MuseFrame])
        let texts = messages.compactMap { ($0["content"] as? [MuseFrame])?.first?["text"] as? String }
        #expect(texts == ["boom\n\nCommand exited with code 1", saved])
    }

    @Test func aCommandThatPrintedAnEnvelopeRereadsAsItRan() throws {
        let fixture = MuseAdapterTests.Fixture(), bridge = try fixture.open()
        let printed = Self.envelope(#""exit_code":1,"terminal_status":"failed","output":"zzz","truncated":false}"#)
        let quoted = String(decoding: try JSONEncoder().encode(printed), as: UTF8.self)
        let ran = Self.envelope(#""exit_code":0,"terminal_status":"completed","output":"# + quoted + "}")
        #expect(try result(tool: "bash", output: ran, status: "completed", bridge, fixture) == [printed, printed])
        let messages = try #require(try bridge.history.page([:])["messages"] as? [MuseFrame])
        #expect(messages.compactMap { ($0["content"] as? [MuseFrame])?.first?["text"] as? String }.last == printed)

        // Another harness's result, which was never Muse's envelope.
        let seed = fixture.directory.appendingPathComponent("seed.json")
        try JSONSerialization.data(withJSONObject: ["messages": [
            ["role": "toolResult", "toolName": "bash", "toolCallId": "pi", "timestamp": 1, "content": [["type": "text", "text": printed]]],
        ]]).write(to: seed)
        let handed = try MuseHistory(home: fixture.directory, session: "handed", seed: seed)
        let taken = try #require(try handed.page([:])["messages"] as? [MuseFrame])
        #expect((taken.first?["content"] as? [MuseFrame])?.first?["text"] as? String == printed)
    }
}
