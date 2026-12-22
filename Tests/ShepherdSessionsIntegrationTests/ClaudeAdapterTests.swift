import Foundation
import ShepherdRemote
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

struct ClaudeAdapterTests {
    private let scratch = ScratchDirectories()

    private struct EmptyKeys: ClaudeAPIKeyStore {
        func read() -> String? { nil }
        func write(_ value: String?) throws {}
    }

    /// Claude Code, not Shepherd, decides which models an account offers.
    @Test func modelListComesFromClaudeCodeInitialize() throws {
        let root = try scratch.make()
        let cli = root.appendingPathComponent("claude")
        try #"""
        #!/bin/sh
        set -eu
        read -r request
        case "$request" in *'"subtype":"initialize"'*) ;; *) exit 3 ;; esac
        echo '{"type":"system","subtype":"noise"}'
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-0","response":{"models":[{"value":"default","displayName":"Default (recommended)","resolvedModel":"claude-opus-5-6","supportsEffort":true,"supportedEffortLevels":["low","max","turbo"]},{"value":"fable","displayName":"Fable 5.2","resolvedModel":"claude-fable-5-2","supportsEffort":true,"supportedEffortLevels":["low","medium","high","xhigh","max"],"supportsFastMode":true},{"value":"opus","displayName":"Opus 5.6","resolvedModel":"claude-opus-5-6","supportsEffort":true,"supportedEffortLevels":["low","max","turbo"]},{"value":"opus[1m]","displayName":"Opus 5.6 (1M)","resolvedModel":"claude-opus-5-6","supportsEffort":true,"supportedEffortLevels":["high"]},{"value":"claude-opus-5","resolvedModel":"claude-opus-5","supportsEffort":false},{"value":"--dangerous"},{"value":"sonnet","resolvedModel":"--model=x"},{"value":"opus; rm"}]}}}'
        read -r never
        """#.write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        let account = ClaudeAccount(executable: cli, root: root.appendingPathComponent("profile"), keys: EmptyKeys())
        let models = try account.availableModels()
        // Rows are named by the model they run; `default` only picks the first row.
        #expect(models == [.init(id: "claude-opus-5-6", effortLevels: ["low", "max"], name: "Opus 5.6"),
                           .init(id: "claude-fable-5-2", effortLevels: ["low", "medium", "high", "xhigh", "max"], name: "Fable 5.2", fast: true),
                           .init(id: "opus[1m]", effortLevels: ["high"], name: "Opus 5.6 (1M)"),
                           .init(id: "claude-opus-5", effortLevels: []),
                           .init(id: "sonnet", effortLevels: [])])
        // The Fast switch is offered only where Claude Code says fast mode works.
        #expect(ClaudeHarness.tiers(models) == ["anthropic/claude-fable-5-2": ["standard", "fast"]])
    }

    @Test func attachedSkillReachesClaudeAndRendersAsAnAttachment() async throws {
        let root = try scratch.make()
        let manifest = root.appendingPathComponent("SKILL.md")
        let text = "---\nname: taste\ndescription: Review typography\ndisable-model-invocation: true\n---\nReview the baseline."
        try text.write(to: manifest, atomically: true, encoding: .utf8)
        let cli = root.appendingPathComponent("fixture-cli")
        // The CLI starts in the project, not Shepherd's private thread folder.
        let project = root.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let fixture = #"""
        #!/bin/sh
        test "$PWD" -ef "PROJECT" || exit 3
        # Full permissions like every harness: never restricted mode, nothing to approve.
        case " $* " in *" --restricted "*) exit 4 ;; esac
        case " $* " in *" --permission-mode bypassPermissions "*) ;; *) exit 5 ;; esac
        # Claude Code drops bypassPermissions when the subprocess scrub is on.
        test -z "${CLAUDE_CODE_SUBPROCESS_ENV_SCRUB:-}" || exit 8
        case " $* " in *" --tools default "*) ;; *) exit 6 ;; esac
        case " $* " in *" --disallowedTools CronCreate,"*) ;; *) exit 7 ;; esac
        test "$CLAUDE_CONFIG_DIR" -ef "ROOT/profile/config" || exit 1
        test -z "${SHEPHERD_CLAUDE_SKILLS-}" || exit 2
        case "$*" in *'"fastMode":true'*) ;; *) exit 9 ;; esac
        IFS= read -r request
        printf '%s' "$request" > "ROOT/received"
        echo '{"type":"system","subtype":"notification","key":"fast-mode-overage-rejected","text":"Fast mode disabled · Out of usage credits"}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"ok"}],"usage":{"speed":"standard"}}}'
        echo '{"type":"result","is_error":false,"result":"ok","fast_mode_state":"on"}'
        """#.replacingOccurrences(of: "PROJECT", with: project.path).replacingOccurrences(of: "ROOT", with: root.path)
        try PiHome.write(Data(fixture.utf8), to: cli, mode: 0o700)
        let file = root.appendingPathComponent("messages.jsonl")
        let frames = Locked<[Data]>([])
        let relay = ClaudeToolRelay { data in frames.withValue { $0.append(data) } }
        let account = ClaudeAccount(executable: cli, root: root.appendingPathComponent("profile"), keys: EmptyKeys())
        let adapter = try ClaudeAdapter(["--model", "sonnet", "--session", file.path, "--instructions", cli.path,
                                         "--executable", cli.path, "--workspace", project.path, "--tools", "default",
                                         "--mcp-config", root.appendingPathComponent("mcp.json").path, "--fast-mode", "on"],
                                        account: account, relay: relay, skillRoots: [root])
        func lastResponse() throws -> [String: Any] {
            let frame = try #require(frames.withValue { $0.last })
            return try #require(JSONSerialization.jsonObject(with: frame) as? [String: Any])
        }
        try adapter.receive(["type": "get_commands", "id": "list"])
        let data = try #require(try lastResponse()["data"] as? [String: Any])
        let commands = try #require(data["commands"] as? [[String: String]])
        #expect(commands.map { $0["name"] } == ["skill:taste"])
        #expect(commands.first?["source"] == "skill")
        try adapter.receive(["type": "prompt", "message": "/skill:taste Check $taste and " + "\u{60}$taste\u{60} $HOME"])
        try await eventually("Claude skill turn") {
            frames.withValue { $0.contains { String(decoding: $0, as: UTF8.self).contains("agent_settled") } }
        }
        let input = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("received"))) as? [String: Any]
        let user = try #require(input?["message"] as? [String: Any])
        let body = try #require((user["content"] as? [[String: String]])?.first?["text"])
        let parsed = try #require(NativeSentCommand.parse(body, typed: nil))
        #expect(parsed.name == "taste" && parsed.location == manifest.path)
        #expect(parsed.text == "Review the baseline.")
        #expect(parsed.words == "Check and \u{60}$taste\u{60} $HOME")
        let saved = try String(contentsOf: file, encoding: .utf8)
        // Claude Code's own notification, said once, not the generic note too.
        #expect(saved.contains("Fast mode disabled: Out of usage credits. This turn ran at standard speed."))
        #expect(!saved.contains("answered at standard speed"))
        try adapter.receive(["type": "get_state", "id": "state"])
        let state = try #require(try lastResponse()["data"] as? [String: Any])
        #expect((state["model"] as? [String: Any])?["serviceTiers"] as? [String] == ["standard", "fast"])
        let system = try String(contentsOf: root.appendingPathComponent("system.md"), encoding: .utf8)
        #expect(!system.contains("Review typography"))
        let before = try Data(contentsOf: file)
        let first = try #require(before.split(separator: 10).first)
        let row = try #require(JSONSerialization.jsonObject(with: first) as? [String: Any])
        #expect((row["content"] as? [[String: String]])?.first?["text"] == body)
        try FileManager.default.removeItem(at: manifest)
        try adapter.receive(["type": "refresh_skills", "id": "refresh"])
        try adapter.receive(["type": "get_commands", "id": "list"])
        let refreshed = try lastResponse()
        #expect(((refreshed["data"] as? [String: Any])?["commands"] as? [[String: String]])?.isEmpty == true)
        try adapter.receive(["type": "prompt", "id": "stale", "message": "/skill:taste Review"])
        let refused = try lastResponse()
        #expect(refused["success"] as? Bool == false)
        #expect(try Data(contentsOf: file) == before)
    }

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
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"call1","name":"Read","input":{"file_path":"docs/SKILL.md"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"call1","content":"Instructions"}]}}'
        echo '{"type":"stream_event","event":{"index":0,"delta":{"type":"text_delta","text":"answer"}}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"answer"}],"usage":{"input_tokens":5,"cache_read_input_tokens":4,"output_tokens":2}}}'
        echo '{"type":"result","is_error":false,"total_cost_usd":0.03,"modelUsage":{"sonnet":{"contextWindow":200000}},"usage":{"input_tokens":11,"output_tokens":2,"cache_read_input_tokens":4}}'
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
            #expect(lines.count == 1 + 4 * turn)
            let roles = results.compactMap { event -> String? in
                guard event["type"] as? String == "message_end" else { return nil }
                return (event["message"] as? [String: Any])?["role"] as? String
            }
            #expect(roles.suffix(3) == ["assistant", "toolResult", "assistant"])
            let history = try lines.suffix(3).map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            #expect(history.compactMap { $0?["role"] as? String } == ["assistant", "toolResult", "assistant"])
            #expect(results.contains { $0["type"] as? String == "session_stats_changed" })
            let context = try #require(stats["contextUsage"] as? [String: Any])
            #expect(context["tokens"] as? Int == 11)
            #expect(context["contextWindow"] as? Int == 200000)
            #expect(String(decoding: try #require(lines.last), as: UTF8.self).contains("answer"))
        }
    }
}
