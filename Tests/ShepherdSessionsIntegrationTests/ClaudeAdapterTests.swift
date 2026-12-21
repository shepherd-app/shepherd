import Foundation
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

struct ClaudeAdapterTests {
    private let scratch = ScratchDirectories()

    @Test func nativeResumeCarriesPriorTurnsOnceAndAccumulatesThreadStats() async throws {
        let root = try scratch.make()
        let cli = root.appendingPathComponent("fixture-cli")
        let file = root.appendingPathComponent("messages.jsonl")
        let seed = root.appendingPathComponent("handoff.json")
        try Data(#"{"version":1,"messages":[{"role":"user","content":"previous text","timestamp":1}]}"#.utf8).write(to: seed)
        let fixture = #"""
        #!/bin/sh
        set -eu
        test -z "${SHEPHERD_SOCKET-}${SHEPHERD_AGENT_ID-}"
        case " $* " in *" --strict-mcp-config "*) ;; *) exit 1 ;; esac
        IFS= read -r request
        if test -f sent; then
            case " $* " in *" --resume 12345678-1234-4123-8123-123456789101 "*) ;; *) exit 2 ;; esac
            case "$request" in *"previous text"*) exit 3 ;; esac
        else
            case "$request" in *"previous text"*) ;; *) exit 4 ;; esac
        fi
        touch sent
        echo '{"type":"system","subtype":"init","session_id":"12345678-1234-4123-8123-123456789101"}'
        echo '{"type":"stream_event","event":{"index":0,"delta":{"type":"text_delta","text":"answer"}}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"answer"}]}}'
        echo '{"type":"result","is_error":false,"total_cost_usd":0.03,"usage":{"input_tokens":11,"output_tokens":2,"cache_read_input_tokens":4}}'
        """#
        try PiHome.write(Data(fixture.utf8), to: cli, mode: 0o700)
        let args = ["--model", "sonnet", "--session", file.path, "--seed-history", seed.path,
                    "--instructions", cli.path, "--executable", cli.path, "--workspace", root.path,
                    "--tools", "Read", "--mcp-config", root.appendingPathComponent("mcp.json").path]
        for turn in 1...2 {
            let frames = Locked<[Data]>([])
            let relay = ClaudeToolRelay { data in frames.withValue { $0.append(data) } }
            let adapter = try ClaudeAdapter(args, relay: relay)
            try adapter.receive(["type": "prompt", "message": "turn \(turn)"])
            try await eventually("Claude Code settled") {
                frames.withValue { $0.contains(where: { String(decoding: $0, as: UTF8.self).contains("agent_settled") }) }
            }
            try adapter.receive(["type": "get_session_stats"])
            let results = try frames.withValue { $0 }.map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] ?? [:] }
            #expect(results.contains { $0["type"] as? String == "message_update" })
            let stats = try #require(results.last?["data"] as? [String: Any])
            #expect((stats["tokens"] as? [String: Int])?["total"] == 17 * turn)
            #expect(stats["cost"] as? Double == 0.03 * Double(turn))
            let lines = try Data(contentsOf: file).split(separator: 10)
            #expect(lines.count == 1 + 2 * turn)
            #expect(String(decoding: try #require(lines.last), as: UTF8.self).contains("answer"))
        }
    }
}
