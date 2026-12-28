import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

struct ClaudeAdapterTests {
    private let scratch = ScratchDirectories()

    struct EmptyKeys: ClaudeAPIKeyStore {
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
        let account = ClaudeAccount(executable: cli, root: root.appendingPathComponent("profile"), keys: EmptyKeys(),
                                    temporary: root.appendingPathComponent("tmp"))
        let models = try account.availableModels().models
        // Rows are named by the model they run; `default` only picks the first row.
        #expect(models == [.init(id: "claude-opus-5-6", effortLevels: ["low", "max"], name: "Opus 5.6"),
                           .init(id: "claude-fable-5-2", effortLevels: ["low", "medium", "high", "xhigh", "max"], name: "Fable 5.2", fast: true),
                           .init(id: "opus[1m]", effortLevels: ["high"], name: "Opus 5.6 (1M)"),
                           .init(id: "claude-opus-5", effortLevels: []),
                           .init(id: "sonnet", effortLevels: [], effortKnown: false)])
        // The Fast switch is offered only where Claude Code says fast mode works.
        #expect(ClaudeHarness.tiers(models) == ["anthropic/claude-fable-5-2": ["standard", "fast"]])
    }

    /// A CLI that reports its built-in list until one has stayed open long enough to download the catalog.
    private func coldAccount(downloads: Bool, keys: any ClaudeAPIKeyStore = EmptyKeys()) throws -> ClaudeAccount {
        let root = try scratch.make(), cli = root.appendingPathComponent("claude"), catalog = root.appendingPathComponent("catalog").path
        try #"""
        #!/bin/sh
        read -r request
        reply() { echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-0","response":{"models":['"$1"']}}}'; }
        if [ -f "CATALOG" ]; then
            reply '{"value":"default","displayName":"Default (recommended)","resolvedModel":"claude-opus-5-6"},{"value":"opus","displayName":"Opus 5.6","resolvedModel":"claude-opus-5-6"},{"value":"claude-opus-5-5","displayName":"Opus 5.5","resolvedModel":"claude-opus-5-5","overflow":true}'
        else
            reply '{"value":"default","displayName":"Default (recommended)","resolvedModel":"claude-opus-5-6"},{"value":"opus","displayName":"Opus","resolvedModel":"claude-opus-5-6"}'
            sleep 1
            DOWNLOADS && : > "CATALOG"
        fi
        read -r never
        """#.replacingOccurrences(of: "CATALOG", with: catalog).replacingOccurrences(of: "DOWNLOADS", with: downloads ? "true" : "false")
            .write(to: cli, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        return ClaudeAccount(executable: cli, root: root.appendingPathComponent("profile"), keys: keys, temporary: root.appendingPathComponent("tmp"))
    }

    /// A new sign-in never waits on the download, and never sees the built-in list.
    @Test func aNewInstallListsAWholeCatalogAtOnceThenItsOwn() throws {
        let account = try coldAccount(downloads: true)
        let first = try account.availableModels()
        #expect(first.models == ClaudeAccount.shipped && first.downloading)
        #expect(try account.downloadedModels()?.map(\.name) == ["Opus 5.6", "Opus 5.5"])
        let now = try account.availableModels()
        #expect(now.models.map(\.name) == ["Opus 5.6", "Opus 5.5"] && !now.downloading)
    }

    @Test func aCatalogThatNeverComesIsNotTheBuiltInList() throws {
        #expect(try coldAccount(downloads: false).downloadedModels(wait: 1) == nil)
    }

    @Test func anAPIKeyAccountListsTheWholeCatalog() throws {
        struct Key: ClaudeAPIKeyStore {
            func read() -> String? { "placeholder" }
            func write(_ value: String?) throws {}
        }
        let account = try coldAccount(downloads: false, keys: Key())
        let listed = try account.availableModels()
        #expect(listed.models == ClaudeAccount.shipped && !listed.downloading)
        // Suggestions aren't authority. No subscription download or invented effort for a key.
        let offered = ClaudeHarness.listing(try account.reportedModels())
        #expect(offered.models == ["anthropic/claude-opus-5-6"])
        #expect(offered.withoutThinking == [] && offered.thinkingLevels == ["anthropic/claude-opus-5-6": []])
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
        let account = ClaudeAccount(executable: cli, root: root.appendingPathComponent("profile"), keys: EmptyKeys(),
                                    temporary: root.appendingPathComponent("tmp"))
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

    /// An adapter lives as long as its thread's engine: each turn still sends AGENTS.md as it is now.
    @Test func eachTurnReadsTheInstructionsAsTheyAreNow() async throws {
        let root = try scratch.make()
        let cli = root.appendingPathComponent("claude"), instructions = root.appendingPathComponent("instructions.md")
        try PiHome.write(Data("#!/bin/sh\nIFS= read -r request\necho '{\"type\":\"result\",\"is_error\":false}'\n".utf8), to: cli, mode: 0o700)
        try Data("Thread rules.".utf8).write(to: instructions)
        let agents = root.appendingPathComponent(InstructionFile.agents.fileName)
        let frames = Locked<[Data]>([])
        let adapter = try ClaudeAdapter(["--model", "sonnet", "--session", root.appendingPathComponent("messages.jsonl").path,
                                         "--instructions", instructions.path, "--executable", cli.path, "--workspace", root.path,
                                         "--tools", "Read", "--mcp-config", root.appendingPathComponent("mcp.json").path,
                                         "--agents-directory", root.path, "--user-home", root.path],
                                        account: ClaudeAccount(executable: cli, root: root.appendingPathComponent("profile"), keys: EmptyKeys(),
                                                               temporary: root.appendingPathComponent("tmp")),
                                        relay: ClaudeToolRelay { data in frames.withValue { $0.append(data) } })
        for (turn, words) in ["Use tabs.", "Use spaces."].enumerated() {
            try Data(words.utf8).write(to: agents)
            try adapter.receive(["type": "prompt", "message": "go"])
            try await eventually("turn \(turn + 1)") {
                frames.withValue { $0.filter { String(decoding: $0, as: UTF8.self).contains("agent_settled") }.count } == turn + 1
            }
            let system = try String(contentsOf: root.appendingPathComponent("system.md"), encoding: .utf8)
            #expect(system.contains(words) && system.contains("Thread rules."))
        }
    }

    /// An update or a rollback moves the active runtime under an adapter that is already open: each turn and
    /// `complete` run the one active now, and only after its signer is checked.
    @Test func eachTurnRunsTheRuntimeThatIsActiveNow() async throws {
        let root = try scratch.make()
        let store = root.appendingPathComponent("harnesses", isDirectory: true)
        let claude = store.appendingPathComponent("claude", isDirectory: true)
        func program(_ version: String) -> URL { claude.appendingPathComponent("versions/\(version)/claude") }
        for version in ["1.0.0", "2.0.0", "3.0.0"] {
            let cli = program(version)
            try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
            let body = """
            #!/bin/sh
            IFS= read -r request
            echo \(version) >> "\(root.path)/ran"
            case " $* " in *" --no-session-persistence "*) echo '{"type":"result","is_error":false,"result":"title"}' ;;
            *) echo '{"type":"result","is_error":false}' ;;
            esac
            """
            try PiHome.write(Data(body.utf8), to: cli, mode: 0o700)
        }
        func activate(_ version: String) throws {
            try Data(#"{"active":"\#(version)"}"#.utf8).write(to: claude.appendingPathComponent("current.json"), options: .atomic)
        }
        func ran() -> [String] {
            ((try? String(contentsOf: root.appendingPathComponent("ran"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        try activate("1.0.0")
        let account = ClaudeAccount(executable: program("1.0.0"), root: root.appendingPathComponent("profile"), keys: EmptyKeys(),
                                    temporary: root.appendingPathComponent("tmp"), runtimes: HarnessRuntimeStore(root: store),
                                    verify: { if $0.path.contains("3.0.0") { throw CocoaError(.executableNotLoadable) } })
        let frames = Locked<[Data]>([])
        let instructions = root.appendingPathComponent("instructions.md")
        try Data().write(to: instructions)
        let adapter = try ClaudeAdapter(["--model", "sonnet", "--session", root.appendingPathComponent("messages.jsonl").path,
                                         "--instructions", instructions.path, "--executable", program("1.0.0").path,
                                         "--workspace", root.path, "--tools", "Read",
                                         "--mcp-config", root.appendingPathComponent("mcp.json").path],
                                        account: account, relay: ClaudeToolRelay { data in frames.withValue { $0.append(data) } })
        func events() throws -> [[String: Any]] {
            try frames.withValue { $0 }.map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] ?? [:] }
        }
        func turn(_ count: Int) async throws {
            try adapter.receive(["type": "prompt", "id": "turn", "message": "go"])
            try await eventually("turn \(count)") { try events().filter { $0["type"] as? String == "agent_settled" }.count >= count }
        }
        func complete(_ id: String) async throws -> Bool {
            try adapter.receive(["type": "complete", "id": id, "prompt": "Name it"])
            try await eventually("answer \(id)") { try events().contains { $0["id"] as? String == id } }
            return try events().first { $0["id"] as? String == id }?["success"] as? Bool == true
        }
        try await turn(1)
        try activate("2.0.0")
        try await turn(2)
        #expect(try await complete("updated"))
        try activate("1.0.0")
        try await turn(3)
        #expect(ran() == ["1.0.0", "2.0.0", "2.0.0", "1.0.0"])
        // A runtime that fails the signer check runs nothing.
        try activate("3.0.0")
        try adapter.receive(["type": "prompt", "id": "refused", "message": "go"])
        #expect(try events().last { $0["id"] as? String == "refused" }?["success"] as? Bool == false)
        #expect(try await complete("unsigned") == false)
        #expect(ran().count == 4)
    }

    private typealias Frame = ClaudeAdapter.Frame

    private struct GateFixture {
        let root: URL
        let adapter: ClaudeAdapter
        let frames = Locked<[Data]>([])

        init(_ root: URL, timeout: TimeInterval = 30, followUp: TimeInterval = 30, steerWait: TimeInterval = 15, script: String) throws {
            self.root = root
            let cli = root.appendingPathComponent("fixture-cli")
            let body = "#!/bin/sh\nset -eu\nrecord() { IFS= read -r line; printf '%s\\n' \"$line\" >> received; }\n" + script
            try PiHome.write(Data(body.utf8), to: cli, mode: 0o700)
            let relay = ClaudeToolRelay { [frames] data in frames.withValue { $0.append(data) } }
            adapter = try ClaudeAdapter(["--model", "sonnet", "--session", root.appendingPathComponent("messages.jsonl").path,
                                         "--executable", cli.path, "--workspace", root.path, "--instructions", cli.path,
                                         "--tools", "default", "--mcp-config", root.appendingPathComponent("mcp.json").path],
                                        relay: relay, gateTimeout: timeout, backgroundFollowUp: followUp, steerWait: steerWait)
        }

        func read(_ name: String) throws -> [Frame] {
            try Data(contentsOf: root.appendingPathComponent(name)).split(separator: 10).map {
                try #require(JSONSerialization.jsonObject(with: $0) as? Frame)
            }
        }

        func events(_ type: String) throws -> [Frame] {
            try frames.withValue { $0 }.compactMap { data in
                let event = try JSONSerialization.jsonObject(with: data) as? Frame
                return event?["type"] as? String == type ? event : nil
            }
        }

        @discardableResult func event(_ type: String, index: Int = 0) async throws -> Frame {
            try await eventually(type) { try events(type).count > index }
            return try events(type)[index]
        }

        func answer(_ request: Frame, _ fields: Frame) throws {
            let type = try #require(request["type"] as? String).replacingOccurrences(of: "_request", with: "_response")
            try adapter.receive(fields.merging(["type": type, "id": try #require(request["id"] as? String)]) { $1 })
        }
    }

    private struct OptionsFixture {
        let root: URL
        let account: ClaudeAccount
        let adapter: ClaudeAdapter
        let frames = Locked<[Data]>([])

        init(_ root: URL, tools: String = "default", thread: String = ".", thinking: String? = nil, helperModel: String? = nil) throws {
            self.root = root
            let cli = root.appendingPathComponent("fixture-cli")
            // Records each turn's arguments and environment, then says what the model's window is.
            let body = #"""
            #!/bin/sh
            cd "ROOT"
            : > args
            for word in "$@"; do printf '%s\n' "$word" >> args; done
            /usr/bin/env > environment
            IFS= read -r request
            echo '{"type":"system","subtype":"init","session_id":"11111111-1111-1111-1111-111111111111"}'
            echo '{"type":"result","is_error":false,"result":"ok","modelUsage":{"claude-sonnet-5":{"contextWindow":1000000}}}'
            """#.replacingOccurrences(of: "ROOT", with: root.path)
            try PiHome.write(Data(body.utf8), to: cli, mode: 0o700)
            let profile = root.appendingPathComponent("profile")
            account = ClaudeAccount(executable: cli, root: profile, keys: EmptyKeys())
            _ = try account.isolatedEnvironment()
            ClaudeOptions.saveEffortModels(["sonnet"], root: profile)
            let instructions = root.appendingPathComponent("instructions.md")
            try PiHome.write(Data("Work.".utf8), to: instructions, mode: 0o600)
            let folder = root.appendingPathComponent(thread, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let arguments: [String]
            if let helperModel {
                let runtime = root.appendingPathComponent("harnesses/claude")
                let version = runtime.appendingPathComponent("versions/1.0.0")
                try FileManager.default.createDirectory(at: version, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: cli, to: version.appendingPathComponent("claude"))
                try Data(#"{"active":"1.0.0"}"#.utf8).write(to: runtime.appendingPathComponent("current.json"))
                try Data("Review.".utf8).write(to: folder.appendingPathComponent("prompt.md"))
                let suffix = helperModel.firstMatch(of: HostChildren.thinkingSuffix)
                let model = suffix.map { String(helperModel[..<$0.range.lowerBound]) } ?? helperModel
                let run = ChildLauncher.Run(id: "helper", dir: folder, cwd: root.path, engine: .claude,
                                            model: model, thinking: suffix.map { String($0.output.1) }, tools: ["read"],
                                            inheritProjectContext: false, skills: [], extensions: [])
                let command = try ClaudeHarness(support: root).helper(run, instructions: root, userHome: root.path)
                #expect(command.argv.contains("--helper"))
                arguments = Array(command.argv.dropFirst(2)) + ["--mcp-config", folder.appendingPathComponent("mcp.json").path]
            } else {
                arguments = ["--model", "sonnet", "--session", folder.appendingPathComponent("messages.jsonl").path,
                             "--executable", cli.path, "--workspace", root.path, "--instructions", instructions.path,
                             "--tools", tools, "--mcp-config", root.appendingPathComponent("mcp.json").path]
                    + (thinking.map { ["--thinking", $0] } ?? [])
            }
            adapter = try ClaudeAdapter(arguments, account: account,
                                        relay: ClaudeToolRelay { [frames] data in frames.withValue { $0.append(data) } })
        }

        /// One turn with `options` chosen: the CLI's arguments, its settings and its environment.
        func turn(_ options: [String: String]) async throws -> (args: [String], settings: [String: Any], env: [String: String]) {
            try ClaudeOptions.write(["claude": options], root: account.root)
            func settled() -> Int { frames.withValue { $0.filter { String(decoding: $0, as: UTF8.self).contains("agent_settled") }.count } }
            let before = settled()
            try adapter.receive(["type": "prompt", "message": "hello"])
            try await eventually("the turn") { settled() > before }
            let args = try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8).split(separator: "\n").map(String.init)
            let index = try #require(args.firstIndex(of: "--settings"))
            let settings = try #require(JSONSerialization.jsonObject(with: Data(args[index + 1].utf8)) as? [String: Any])
            let lines = try String(contentsOf: root.appendingPathComponent("environment"), encoding: .utf8).split(separator: "\n")
            let env = Dictionary(lines.compactMap { line -> (String, String)? in
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
            }, uniquingKeysWith: { $1 })
            return (args, settings, env)
        }
    }

    @Test func helperOffReachesTheCLIAndOmissionStaysOmitted() async throws {
        let off = try OptionsFixture(scratch.make(), helperModel: "anthropic/sonnet:off")
        let disabled = try await off.turn(["thinkingSummaries": "on"]).args
        let index = try #require(disabled.firstIndex(of: "--thinking"))
        #expect(disabled[index + 1] == "disabled")
        #expect(!disabled.contains("--effort") && !disabled.contains("--thinking-display"))
        let omitted = try OptionsFixture(scratch.make(), helperModel: "anthropic/sonnet")
        let defaults = try await omitted.turn(["thinkingSummaries": "on"]).args
        #expect(!defaults.contains("--thinking") && !defaults.contains("--effort"))
    }

    @Test(arguments: [false, true])
    func explicitOffDisablesThinkingEvenWithSummaries(summaries: Bool) async throws {
        let options = ["thinkingSummaries": summaries ? "on" : "off"]
        let off = try OptionsFixture(scratch.make(), thinking: "off")
        let disabled = try await off.turn(options).args
        let index = try #require(disabled.firstIndex(of: "--thinking"))
        #expect(disabled[index + 1] == "disabled")
        #expect(disabled.filter { $0 == "--thinking" }.count == 1)
        #expect(!disabled.contains("--thinking-display") && !disabled.contains("--effort"))

        let omitted = try OptionsFixture(scratch.make())
        let defaults = try await omitted.turn(options).args
        #expect(!defaults.contains("--effort"))
        if summaries {
            #expect(defaults.joined(separator: " ").contains("--thinking adaptive --thinking-display summarized"))
        } else {
            #expect(!defaults.contains("--thinking") && !defaults.contains("--thinking-display"))
        }
    }

    /// Settings ▸ Claude Code reaches the next turn's CLI, and an untouched page sends what Shepherd always sent.
    @Test func eachSettingReachesTheNextTurnAndTheDefaultAddsNothing() async throws {
        let f = try OptionsFixture(scratch.make())
        let plain = try await f.turn([:])
        #expect(plain.settings.keys.sorted() == ["autoMemoryEnabled", "claudeMdExcludes", "disableAllHooks", "disableBundledSkills",
                                                 "disableSkillShellExecution"])
        #expect(!plain.args.contains("--thinking") && !plain.args.contains("--thinking-display"))
        #expect(!plain.args.joined(separator: " ").contains("WebSearch"))
        #expect(plain.env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] == "1" && plain.env["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == "1")
        for key in ["BASH_DEFAULT_TIMEOUT_MS", "DISABLE_TELEMETRY", "DISABLE_ERROR_REPORTING"] {
            #expect(plain.env[key] == nil, "\(key)")
        }
        #expect(plain.env["BASH_MAX_TIMEOUT_MS"] == "7200000")

        let chosen = try await f.turn(["answerStyle": "Concise", "thinkingSummaries": "on", "webAccess": "off", "memory": "on",
                                       "commitCredit": "off", "compactAt": "60", "commandTimeLimit": "1200", "usageData": "off"])
        #expect(chosen.settings["outputStyle"] as? String == "Concise")
        #expect(chosen.settings["autoMemoryEnabled"] as? Bool == false, "this Claude session started without memory")
        #expect((chosen.settings["claudeMdExcludes"] as? [String])?.contains("**/CLAUDE.md") == true)
        #expect(chosen.settings["attribution"] as? NSDictionary == ["commit": "", "pr": "", "sessionUrl": false] as NSDictionary)
        #expect(chosen.settings["autoCompactWindow"] as? Int == 633_000, "compaction starts at 60% of the window the last turn reported")
        #expect(chosen.args.joined(separator: " ").contains("--thinking adaptive --thinking-display summarized"))
        #expect(chosen.args[try #require(chosen.args.firstIndex(of: "--disallowedTools")) + 1].hasSuffix("WebSearch,WebFetch"))
        #expect(chosen.env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] == "1")
        #expect(chosen.env["BASH_DEFAULT_TIMEOUT_MS"] == nil && chosen.env["BASH_MAX_TIMEOUT_MS"] == "7200000",
                "a time limit an earlier build stored changes nothing")
        #expect(chosen.env["DISABLE_TELEMETRY"] == "1" && chosen.env["DISABLE_ERROR_REPORTING"] == "1")
    }

    /// The window a thread's turn reported is the model's: another thread compacts at its share from its first message.
    @Test func aNewThreadKnowsAModelsWindowFromItsFirstMessage() async throws {
        let root = try scratch.make()
        let first = try await OptionsFixture(root, thread: "first").turn(["compactAt": "60"])
        #expect(first.settings["autoCompactWindow"] == nil, "no turn has said what the window is")
        let second = try await OptionsFixture(root, thread: "second").turn(["compactAt": "60"])
        #expect(second.settings["autoCompactWindow"] as? Int == 633_000)
    }

    /// Memory is taken as a Claude session starts and kept for it, since a resumed one keeps its first system prompt.
    @Test func memoryIsWhatItWasWhenTheThreadStarted() async throws {
        let root = try scratch.make()
        let remembering = try OptionsFixture(root, thread: "remembering")
        let first = try await remembering.turn(["memory": "on"])
        #expect(first.settings["autoMemoryEnabled"] == nil)
        #expect((first.settings["claudeMdExcludes"] as? [String])?.contains("**/config/rules/**") == true)
        #expect(first.env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] == nil && first.env["CLAUDE_CODE_DISABLE_CLAUDE_MDS"] == nil)
        let later = try await remembering.turn([:])
        #expect(later.args.contains("--resume"))
        #expect(later.settings["autoMemoryEnabled"] == nil)

        let forgetful = try OptionsFixture(root, thread: "forgetful")
        _ = try await forgetful.turn([:])
        let turnedOn = try await forgetful.turn(["memory": "on"])
        #expect(turnedOn.settings["autoMemoryEnabled"] as? Bool == false)
    }

    /// A side chat keeps no memory, whatever the switch says.
    @Test func aSideChatNeverRemembers() async throws {
        let f = try OptionsFixture(scratch.make(), tools: "Read,Glob,Grep")
        let turn = try await f.turn(["memory": "on"])
        #expect(turn.settings["autoMemoryEnabled"] as? Bool == false)
        #expect(turn.env["CLAUDE_CODE_DISABLE_AUTO_MEMORY"] == "1")
    }

    @Test func completeAnswersOutsideTheConversationWithoutTools() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        case "$*" in *"--no-session-persistence"*) ;; *) exit 5 ;; esac
        case "$*" in *"--resume"*) exit 6 ;; esac
        cat > asked
        echo '{"type":"result","is_error":false,"result":"Fix login bug"}'
        """#)
        try f.adapter.receive(["type": "complete", "id": "title", "prompt": "Task: the login form", "systemPrompt": "Name it"])
        try await eventually("answer") { try f.events("response").contains { $0["command"] as? String == "complete" } }
        let answer = try #require(try f.events("response").first { $0["command"] as? String == "complete" })
        #expect(answer["success"] as? Bool == true)
        #expect((answer["data"] as? Frame)?["text"] as? String == "Fix login bug")
        #expect(try String(contentsOf: f.root.appendingPathComponent("asked"), encoding: .utf8) == "Task: the login form")
        #expect(try Data(contentsOf: f.root.appendingPathComponent("messages.jsonl")).isEmpty)
    }

    /// Claude Code reports its own subagents' work under the call that started them; none of it is the thread's.
    @Test func aSubagentsWordsAndCallsAreNotTheThreads() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"assistant","parent_tool_use_id":null,"message":{"content":[{"type":"tool_use","id":"agent","name":"Agent","input":{}}]}}'
        echo '{"type":"stream_event","parent_tool_use_id":"agent","event":{"index":0,"delta":{"type":"text_delta","text":"inside"}}}'
        echo '{"type":"assistant","parent_tool_use_id":"agent","message":{"content":[{"type":"text","text":"inside"},{"type":"tool_use","id":"render","name":"Bash","input":{}}]}}'
        echo '{"type":"user","parent_tool_use_id":"agent","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"render","content":"ok"}]}}'
        echo '{"type":"user","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"agent","content":"done"}]}}'
        echo '{"type":"result","is_error":false}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        #expect(try f.events("tool_execution_start").map { $0["toolCallId"] as? String } == ["agent"])
        #expect(try f.events("message_update").isEmpty)
        #expect(try !String(contentsOf: f.root.appendingPathComponent("messages.jsonl"), encoding: .utf8).contains("inside"))
    }

    @Test func aCallThatNeverReportedBackIsRecordedAsStopped() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"render","name":"Bash","input":{}}]}}'
        echo '{"type":"result","is_error":false}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        let result = try #require(try f.read("messages.jsonl").first { $0["role"] as? String == "toolResult" })
        #expect(result["toolCallId"] as? String == "render")
        #expect(result["stopReason"] as? String == "aborted")
    }

    /// The reply ends while a background command runs: the turn goes on, takes what the person sends, and ends with the
    /// turn Claude Code takes about the command.
    @Test func theTurnGoesOnUntilBackgroundWorkEnds() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Render"},{"task_id":"w","task_type":"local_bash","description":"upkeep","ambient":true}]}'
        echo '{"type":"result","is_error":false,"total_cost_usd":1}'
        record
        echo '{"type":"user","isReplay":true,"message":{"role":"user","content":[{"type":"text","text":"and this"}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Noted."}]}}'
        echo '{"type":"result","is_error":false,"total_cost_usd":2}'
        record
        echo '{"type":"user","isReplay":true,"message":{"role":"user","content":[{"type":"text","text":"poke"}]}}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"w","task_type":"local_bash","description":"upkeep","ambient":true}]}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Rendered."}]}}'
        echo '{"type":"result","is_error":false,"total_cost_usd":3}'
        echo '{"type":"system","subtype":"session_state_changed","state":"idle"}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        #expect(try await f.event("background_wait")["on"] as? String == "Render")
        #expect(try f.events("agent_end").isEmpty)
        try f.adapter.receive(["type": "prompt", "message": "and this", "streamingBehavior": "followUp"])
        #expect(try await f.event("background_wait", index: 2)["on"] as? String == "Render")
        #expect(try f.events("agent_end").isEmpty, "a turn about the person's message leaves the work running")
        // The stand-in waits for one more line before the command ends.
        try f.adapter.receive(["type": "prompt", "message": "poke", "streamingBehavior": "steer"])
        try await f.event("agent_settled")
        #expect(try f.events("agent_end").count == 1)
        let texts = try f.read("messages.jsonl").compactMap { ($0["content"] as? [Frame])?.first?["text"] as? String }
        #expect(texts == ["go", "and this", "Noted.", "poke", "Rendered."])
        try f.adapter.receive(["type": "get_session_stats", "id": "stats"])
        let stats = try #require(try f.events("response").last?["data"] as? Frame)
        #expect(stats["cost"] as? Double == 3, "each result reports the process's running total")
    }

    /// A helper's report can't wait for background work to end, whether it arrives during the turn or the wait.
    @Test(arguments: [false, true])
    func aReportDuringBackgroundWorkIsTakenAtOnce(duringTheWait: Bool) async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Started."}]}}'
        while [ ! -f go ]; do sleep 0.02; done
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Dev server"}]}'
        echo '{"type":"result","is_error":false}'
        record
        echo '{"type":"user","isReplay":true,"message":{"role":"user","content":[{"type":"text","text":"helper done"}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Read it."}]}}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
        echo '{"type":"result","is_error":false}'
        echo '{"type":"system","subtype":"session_state_changed","state":"idle"}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        func release() throws { try Data().write(to: f.root.appendingPathComponent("go")) }
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("message_end", index: 1)
        if duringTheWait { try release(); try await f.event("background_wait") }
        try f.adapter.receive(["type": "custom_message", "triggerTurn": true, "customType": "shepherd-child", "display": false, "content": "helper done"])
        if !duringTheWait { try release() }
        try await f.event("agent_settled")
        let rows = try f.read("messages.jsonl")
        #expect(rows.compactMap { ($0["content"] as? [Frame])?.first?["text"] as? String } == ["go", "Started.", "helper done", "Read it."])
        #expect(rows.compactMap { $0["customType"] as? String } == ["shepherd-child"])
        #expect(try f.events("queue_update").allSatisfy { $0["steering"] as? [String] == [] && $0["followUp"] as? [String] == [] })
        #expect(try f.events("agent_start").count == 1)
    }

    /// Claude Code dying mid-turn is said as a harness stopping, not as a sign-in that needs a look.
    @Test func claudeCodeDyingMidTurnSaysItStopped() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        exit 3
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        let failed = try #require(try f.read("messages.jsonl").first { $0["errorMessage"] != nil })
        #expect(failed["errorMessage"] as? String == "Claude Code stopped unexpectedly. Retry to resume the conversation.")
    }

    /// A thread's own adapter ends with its Claude Code, so the host says it stopped: no failed turn in the thread.
    @Test func aThreadsAdapterReportsALostClaudeCodeInsteadOfFailingTheTurn() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        exit 3
        """#)
        let lost = Locked(false)
        f.adapter.onCLILost = { lost.withValue { $0 = true } }
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await eventually("Claude Code to be lost") { lost.current }
        #expect(try f.read("messages.jsonl").allSatisfy { $0["errorMessage"] == nil })
        #expect(try f.events("agent_end").isEmpty)
    }

    /// Claude Code's markup around a failed call is its own: the row says the message alone.
    @Test func aFailedCallsRowCarriesNoneOfClaudeCodesMarkup() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}},{"type":"tool_use","id":"t2","name":"Read","input":{}}]}}'
        printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","is_error":true,"content":"PreToolUse:Bash hook error: A hook said no."},{"type":"tool_result","tool_use_id":"t2","is_error":true,"content":"<tool_use_error>Error: No such file.\nTry another.</tool_use_error>"}]}}'
        echo '{"type":"result","is_error":false}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        let said = try f.read("messages.jsonl").filter { $0["role"] as? String == "toolResult" }
            .compactMap { ($0["content"] as? [Frame])?.first?["text"] as? String }
        #expect(said == ["A hook said no.", "Error: No such file.\nTry another."])
    }

    @Test func stopEndsABackgroundWaitAtOnceAndSaysWhatItStopped() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Render the page"}]}'
        echo '{"type":"result","is_error":false}'
        exec sleep 60
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("background_wait")
        try f.adapter.receive(["type": "abort"])
        try await f.event("agent_settled")
        let note = try #require(try f.read("messages.jsonl").first { $0["customType"] as? String == "claude-background" })
        #expect((note["content"] as? [Frame])?.first?["text"] as? String == "Stopped with Claude Code, unfinished: Render the page")
    }

    /// Claude Code leaving while the thread waits on it: the thread says what was left, not that the reply failed.
    @Test func claudeCodeExitingDuringABackgroundWaitNamesTheWork() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Render the page"}]}'
        echo '{"type":"result","is_error":false}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        let rows = try f.read("messages.jsonl")
        #expect(rows.contains { $0["customType"] as? String == "claude-background" })
        #expect(!rows.contains { $0["errorMessage"] != nil })
    }

    /// Told to leave (a SIGTERM), Claude Code stops its work and empties the live set on the way out.
    @Test func claudeCodeStoppingItsWorkOnTheWayOutNamesTheWork() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Render the page"}]}'
        echo '{"type":"result","is_error":false}'
        echo '{"type":"system","subtype":"task_notification","task_id":"b1","status":"stopped","summary":"Render the page"}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        let note = try #require(try f.read("messages.jsonl").first { $0["customType"] as? String == "claude-background" })
        #expect((note["content"] as? [Frame])?.first?["text"] as? String == "Stopped with Claude Code, unfinished: Render the page")
    }

    /// Stop on one task asks Claude Code to end that one: the turn and the other go on, and nothing was "left unfinished".
    @Test func oneBackgroundTaskStopsAloneAndTheHostHearsWhatHappened() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"call","name":"Bash","input":{"command":"make all","run_in_background":true}}]}}'
        echo '{"type":"system","subtype":"task_started","task_id":"b1","tool_use_id":"call","description":"Build"}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Build"},{"task_id":"b2","task_type":"local_bash","description":"Test"}]}'
        echo '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"call","content":"Command running in background with ID: b1. Output is being written to: /tmp/tasks/b1.output. You will be notified."}]}}'
        echo '{"type":"result","is_error":false}'
        record
        id=$(tail -1 received | sed 's/.*"request_id":"\([^"]*\)".*/\1/')
        echo "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\",\"request_id\":\"$id\"}}"
        echo '{"type":"system","subtype":"task_notification","task_id":"b1","status":"stopped","summary":"Build"}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b2","task_type":"local_bash","description":"Test"}]}'
        until [ -f leave ]; do sleep 0.05; done
        """#)
        func rows() throws -> [Frame] { try f.events("background_tasks").last?["tasks"] as? [Frame] ?? [] }
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("background_wait")
        #expect(try rows().map { $0["title"] as? String } == ["Build", "Test"])
        #expect(try rows().first?["detail"] as? String == "make all")
        #expect(try rows().first?["outputFile"] as? String == "/tmp/tasks/b1.output")
        try f.adapter.receive(["type": "stop_background_task", "id": "gone", "taskID": "nope"])
        #expect(try f.events("response").last?["success"] as? Bool == false)
        try f.adapter.receive(["type": "stop_background_task", "id": "stop", "taskID": "b1"])
        try await eventually("the task to stop") { try rows().first?["state"] as? String == "stopped" }
        #expect(try f.events("response").contains { $0["id"] as? String == "stop" && $0["success"] as? Bool == true })
        #expect(try rows().map { $0["state"] as? String } == ["stopped", "running"])
        #expect(try f.events("agent_end").isEmpty, "the turn goes on")
        let asked = try #require(try f.read("received").last?["request"] as? Frame)
        #expect(asked["subtype"] as? String == "stop_task" && asked["task_id"] as? String == "b1")
        // Claude Code leaves: only what nobody stopped was unfinished.
        try Data().write(to: f.root.appendingPathComponent("leave"))
        try await f.event("agent_settled")
        #expect(try rows().isEmpty)
        let note = try #require(try f.read("messages.jsonl").first { $0["customType"] as? String == "claude-background" })
        #expect((note["content"] as? [Frame])?.first?["text"] as? String == "Stopped with Claude Code, unfinished: Test")
    }

    @Test func aWaitWithNoFollowingTurnStillEnds() async throws {
        let f = try GateFixture(scratch.make(), followUp: 0.2, script: #"""
        record
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Render"}]}'
        echo '{"type":"result","is_error":false}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        if read -r extra; then exit 3; fi
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        #expect(try f.read("messages.jsonl").compactMap { $0["errorMessage"] }.isEmpty)
    }

    /// Claude Code 2.1.354 empties the live set just before it starts a helper again, naming it in
    /// `waiting_task_ids`; its `idle` then doesn't mean no turn is coming. A helper that never comes back still ends
    /// after the quiet wait.
    @Test(arguments: [true, false])
    func anIdleWhileAHelperIsStillToStartAgainKeepsStdinOpen(restarts: Bool) async throws {
        let turn = restarts ? #"""
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"a1","task_type":"local_agent","description":"helper"}]}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Reported."}]}}'
        echo '{"type":"result","is_error":false}'
        echo '{"type":"system","subtype":"session_state_changed","state":"idle"}'
        """# : ""
        let f = try GateFixture(scratch.make(), followUp: restarts ? 30 : 0.2, script: #"""
        record
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"helper build"}],"waiting_task_ids":["a1"]}'
        echo '{"type":"result","is_error":false}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[],"waiting_task_ids":["a1"]}'
        echo '{"type":"system","subtype":"session_state_changed","state":"idle"}'
        \#(restarts ? "if read -t 1 -r early; then touch closed-early; fi" : "")
        \#(turn)
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("closed-early").path))
        #expect(try f.read("messages.jsonl").compactMap { $0["errorMessage"] }.isEmpty)
    }

    /// Claude Code reads background work's outcome in a turn of its own, whether the work ended before or after the
    /// first `result`: its hooks are answered, it is recorded, and only then does stdin close.
    @Test(arguments: [false, true])
    func aTurnClaudeCodeStartsItselfIsAnswered(endsBeforeTheResult: Bool) async throws {
        let ended = #"echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'"#
        let result = #"echo '{"type":"result","is_error":false}'"#
        let f = try GateFixture(scratch.make(), script: #"""
        record
        record
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Render"}]}'

        """# + (endsBeforeTheResult ? [ended, result] : [result, ended]).joined(separator: "\n") + "\n" + #"""
        echo '{"type":"system","subtype":"init"}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"look","name":"Read","input":{}}]}}'
        echo '{"type":"control_request","request_id":"hook","request":{"subtype":"hook_callback","callback_id":"PreToolUse","input":{"hook_event_name":"PreToolUse","tool_name":"Read","tool_use_id":"look","tool_input":{}}}}'
        record
        echo '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"look","content":"ok"}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Rendered."}]}}'
        echo '{"type":"result","is_error":false}'
        echo '{"type":"system","subtype":"session_state_changed","state":"idle"}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "set_tool_gate", "enabled": true])
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.answer(f.event("tool_gate_request"), [:])
        try await f.event("agent_settled")
        let received = try f.read("received")
        #expect((received[2]["response"] as? Frame)?["request_id"] as? String == "hook")
        #expect(received[3]["request_id"] as? String == "shepherd-context")
        #expect(try f.events("agent_end").count == 1)
        let rows = try f.read("messages.jsonl")
        #expect(rows.contains { $0["toolCallId"] as? String == "look" })
        #expect((rows.last?["content"] as? [Frame])?.first?["text"] as? String == "Rendered.")
    }

    /// A message written as the turn ends runs as Claude Code's next turn, with stdin still open.
    @Test func aMessageThatArrivesAsTheTurnEndsRunsOnce() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        record
        record
        echo '{"type":"result","is_error":false}'
        echo '{"type":"user","isReplay":true,"message":{"role":"user","content":[{"type":"text","text":"late"}]}}'
        echo '{"type":"control_request","request_id":"hook","request":{"subtype":"hook_callback","callback_id":"PreToolUse","input":{"hook_event_name":"PreToolUse","tool_name":"Read","tool_use_id":"look","tool_input":{}}}}'
        record
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Got it."}]}}'
        echo '{"type":"result","is_error":false}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "set_tool_gate", "enabled": true])
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try f.adapter.receive(["type": "prompt", "message": "late", "streamingBehavior": "steer"])
        try await f.answer(f.event("tool_gate_request"), [:])
        try await f.event("agent_settled")
        let received = try f.read("received")
        #expect((received[3]["response"] as? Frame)?["request_id"] as? String == "hook")
        #expect(received.count == 5)
        let texts = try f.read("messages.jsonl").compactMap { ($0["content"] as? [Frame])?.first?["text"] as? String }
        #expect(texts == ["go", "late", "Got it."])
    }

    /// A CLI that never takes the message is ended, not left to read it with stdin closed, and the next one gets it.
    @Test func aMessageClaudeNeverTakesIsSentAgainOnce() async throws {
        let f = try GateFixture(scratch.make(), steerWait: 0.2, script: #"""
        if [ -f once ]; then
          record
          echo '{"type":"result","is_error":false}'
          record
          echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
          exit 0
        fi
        touch once
        record
        record
        echo '{"type":"result","is_error":false}'
        exec sleep 60
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try f.adapter.receive(["type": "prompt", "message": "late", "streamingBehavior": "steer"])
        try await f.event("agent_settled")
        let received = try f.read("received")
        #expect(received.count == 4)
        #expect(received[2]["priority"] == nil && received[3]["request_id"] as? String == "shepherd-context")
        let rows = try f.read("messages.jsonl")
        #expect(rows.compactMap { ($0["content"] as? [Frame])?.first?["text"] as? String } == ["go", "late"])
        #expect(!rows.contains { $0["errorMessage"] != nil })
    }

    /// Claude Code 2.1.354 reads messages that arrived together as one: a text block each, with a newline after every
    /// one but the last that ends in text. Each is read once: the person's, and a helper's report.
    @Test func messagesClaudeReadsTogetherAreEachReadOnce() async throws {
        let f = try GateFixture(scratch.make(), steerWait: 0.2, script: #"""
        if [ -f once ]; then exit 7; fi
        touch once
        record
        record
        record
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Render"}]}'
        echo '{"type":"result","is_error":false}'
        record
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
        printf '%s\n' '{"type":"user","isReplay":true,"message":{"role":"user","content":[{"type":"text","text":"same\n\n"},{"type":"text","text":"same"},{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBOR"}},{"type":"text","text":"report"}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"All three."}]}}'
        echo '{"type":"result","is_error":false}'
        echo '{"type":"system","subtype":"session_state_changed","state":"idle"}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try f.adapter.receive(["type": "prompt", "message": "same\n", "streamingBehavior": "steer"])
        try f.adapter.receive(["type": "prompt", "message": "same", "streamingBehavior": "steer",
                               "images": [["type": "image", "mimeType": "image/png", "data": "iVBOR"]]])
        try f.adapter.receive(["type": "custom_message", "triggerTurn": true, "customType": "shepherd-child", "display": false, "content": "report"])
        try await f.event("agent_settled")
        let rows = try f.read("messages.jsonl")
        #expect(rows.compactMap { ($0["content"] as? [Frame])?.first?["text"] as? String } == ["go", "same\n", "same", "report", "All three."])
        #expect(!rows.contains { $0["errorMessage"] != nil })
        #expect(try f.events("queue_update").last?["steering"] as? [String] == [])
        #expect(try f.events("agent_start").count == 1)
    }

    /// Claude Code answers a command it refuses without ever echoing it (2.1.354, `local_command_outcome`).
    @Test func aCommandClaudeCodeRefusesIsReadOnce() async throws {
        let f = try GateFixture(scratch.make(), steerWait: 0.2, script: #"""
        if [ -f once ]; then exit 7; fi
        touch once
        record
        record
        echo '{"type":"result","is_error":false,"num_turns":1}'
        echo '{"type":"system","subtype":"init"}'
        echo '{"type":"assistant","message":{"model":"<synthetic>","content":[{"type":"text","text":"/compact isn'\''t available in this environment."}]},"local_command_outcome":{"kind":"unavailable_headless"}}'
        echo '{"type":"result","is_error":false,"num_turns":0}'
        echo '{"type":"system","subtype":"session_state_changed","state":"idle"}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try f.adapter.receive(["type": "prompt", "message": "/compact", "streamingBehavior": "steer"])
        try await f.event("agent_settled")
        let rows = try f.read("messages.jsonl")
        #expect(rows.compactMap { ($0["content"] as? [Frame])?.first?["text"] as? String }
            == ["go", "/compact", "/compact isn't available in this environment."])
        #expect(!rows.contains { $0["errorMessage"] != nil })
        #expect(try f.events("queue_update").last?["steering"] as? [String] == [])
        #expect(try f.events("agent_start").count == 1)
    }

    @Test func steeringLandsMidTurnAndFollowUpsRunAfter() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        case "$*" in *--replay-user-messages*) ;; *) exit 4 ;; esac
        if [ -f turn-one ]; then
          record
          echo '{"type":"result","is_error":false}'
          record
          exit 0
        fi
        touch turn-one
        record
        echo '{"type":"system","subtype":"api_retry","attempt":1,"max_retries":3,"retry_delay_ms":500,"error_status":529}'
        echo '{"type":"stream_event","event":{"index":0,"delta":{"type":"thinking_delta","thinking":"Considering"}}}'
        echo '{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"Considering"},{"type":"tool_use","id":"shot","name":"mcp__shepherd__screenshot","input":{}}]}}'
        record
        echo '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"shot","content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBOR"}}]}]}}'
        echo '{"type":"user","isReplay":true,"message":{"role":"user","content":[{"type":"text","text":"use tabs"}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Using tabs."}]}}'
        echo '{"type":"result","is_error":false}'
        record
        """#)
        try f.adapter.receive(["type": "prompt", "message": "format it"])
        try await f.event("tool_execution_start")
        try f.adapter.receive(["type": "prompt", "message": "use tabs", "streamingBehavior": "steer"])
        try f.adapter.receive(["type": "prompt", "message": "then commit", "streamingBehavior": "followUp"])
        #expect(try await f.event("queue_update")["steering"] as? [String] == ["use tabs"])
        try await f.event("queue_update", index: 1)
        #expect(try f.events("queue_update").contains { $0["followUp"] as? [String] == ["then commit"] })
        // The steer went into the running CLI as a next-priority user message.
        try await eventually("steer written") {
            (try? String(contentsOf: f.root.appendingPathComponent("received"), encoding: .utf8))?.contains(#""priority":"next""#) == true
        }
        try await eventually("follow-up ran") {
            (try? f.read("messages.jsonl"))?.contains { ($0["content"] as? [Frame])?.first?["text"] as? String == "then commit" } == true
        }
        let rows = try f.read("messages.jsonl")
        let users = rows.filter { $0["role"] as? String == "user" }.compactMap { ($0["content"] as? [Frame])?.first?["text"] as? String }
        #expect(users == ["format it", "use tabs", "then commit"])
        let thinking = rows.compactMap { $0["content"] as? [Frame] }.flatMap { $0 }.first { $0["type"] as? String == "thinking" }
        #expect(thinking?["thinking"] as? String == "Considering")
        let image = rows.first { $0["role"] as? String == "toolResult" }.flatMap { ($0["content"] as? [Frame])?.first }
        #expect(image?["data"] as? String == "iVBOR")
        #expect(image?["mimeType"] as? String == "image/png")
        let retry = try f.events("auto_retry_start").first
        #expect(retry?["attempt"] as? Int == 1)
        #expect(try f.events("auto_retry_end").first?["success"] as? Bool == true)
        #expect(try f.events("message_update").contains {
            ($0["assistantMessageEvent"] as? Frame)?["type"] as? String == "thinking_delta"
        })
    }

    @Test func toolAndStopCallbacksRoundTripThroughHost() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-hooks","response":{}}}'
        echo '{"type":"control_request","request_id":"deny","request":{"subtype":"hook_callback","callback_id":"PreToolUse","input":{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"no"},"tool_use_id":"one"}}}'
        echo '{"type":"control_request","request_id":"edit","request":{"subtype":"hook_callback","callback_id":"PreToolUse","input":{"hook_event_name":"PreToolUse","tool_name":"Glob","tool_input":{"pattern":"*"},"tool_use_id":"two"}}}'
        record
        record
        echo '{"type":"control_request","request_id":"post","request":{"subtype":"hook_callback","callback_id":"PostToolUse","input":{"hook_event_name":"PostToolUse","tool_name":"Glob","tool_input":{"pattern":"*.md"},"tool_response":{"files":["a.md"]},"tool_use_id":"two"}}}'
        record
        echo '{"type":"control_request","request_id":"again","request":{"subtype":"hook_callback","callback_id":"Stop","input":{"hook_event_name":"Stop","stop_hook_active":false}}}'
        record
        echo '{"type":"control_request","request_id":"done","request":{"subtype":"hook_callback","callback_id":"Stop","input":{"hook_event_name":"Stop","stop_hook_active":true}}}'
        record
        echo '{"type":"result","is_error":false}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        if read -r extra; then exit 3; fi
        """#)
        try f.adapter.receive(["type": "set_tool_gate", "enabled": true, "results": true])
        try f.adapter.receive(["type": "set_settle_gate", "enabled": true])
        #expect(try f.events("response").compactMap { $0["success"] as? Bool } == [true, true])
        try f.adapter.receive(["type": "prompt", "message": "go"])
        let first = try await f.event("tool_gate_request")
        let second = try await f.event("tool_gate_request", index: 1)
        #expect(first["toolName"] as? String == "bash")
        #expect(first["toolCallId"] as? String == "one")
        #expect((first["arguments"] as? [String: String]) == ["command": "no"])
        #expect(second["toolName"] as? String == "find")
        #expect(first["id"] as? String != second["id"] as? String)
        try f.answer(second, ["action": "allow", "arguments": ["pattern": "*.md"]])
        try f.answer(first, ["action": "deny", "reason": "Not allowed"])
        let post = try await f.event("tool_result_request")
        #expect(post["toolCallId"] as? String == "two")
        #expect(post["isError"] as? Bool == false)
        #expect(post["content"] as? String == #"{"files":["a.md"]}"#)
        try f.answer(post, ["content": "replacement"])
        let stop = try await f.event("settle_gate_request")
        #expect(stop["outcome"] as? String == "completed")
        let rows: [Frame] = [["customType": "shepherd-child", "display": false, "content": "report", "details": ["backgroundReport": true]],
                             ["customType": "shepherd.hook", "display": true, "content": "retry"]]
        try f.answer(stop, ["continue": true, "messages": rows])
        try await f.answer(f.event("settle_gate_request", index: 1), ["continue": false, "messages": []])
        try await f.event("agent_settled")
        let sent = try f.read("received")
        try #require(sent.count == 8)
        let initialize = try #require(sent[0]["request"] as? Frame)
        #expect(initialize["subtype"] as? String == "initialize")
        let hooks = try #require(initialize["hooks"] as? [String: [Frame]])
        for name in ["PreToolUse", "PostToolUse", "Stop", "PreCompact", "PostCompact"] {
            #expect(hooks[name]?.first?["hookCallbackIds"] as? [String] == [name])
        }
        #expect(sent[1]["type"] as? String == "user")
        func output(_ index: Int, _ id: String) throws -> Frame {
            #expect(sent[index]["type"] as? String == "control_response")
            let reply = try #require(sent[index]["response"] as? Frame)
            #expect(reply["request_id"] as? String == id)
            #expect(reply["subtype"] as? String == "success")
            return try #require(reply["response"] as? Frame)
        }
        let edited = try #require(try output(2, "edit")["hookSpecificOutput"] as? Frame)
        #expect(edited["permissionDecision"] as? String == "allow")
        #expect(edited["updatedInput"] as? [String: String] == ["pattern": "*.md"])
        #expect(try output(3, "deny")["hookSpecificOutput"] as? [String: String] == ["hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "Not allowed"])
        #expect(try output(4, "post")["hookSpecificOutput"] as? [String: String] == ["hookEventName": "PostToolUse", "updatedToolOutput": "replacement"])
        #expect(try output(5, "again") as? [String: String] == ["decision": "block", "reason": "report\nretry"])
        #expect(try output(6, "done").isEmpty)
        #expect(sent[7]["request_id"] as? String == "shepherd-context")
        let messages = try f.read("messages.jsonl")
        #expect(messages.compactMap { $0["display"] as? Bool } == [false, true])
        #expect(messages[1]["details"] as? [String: Bool] == ["backgroundReport": true])
    }

    /// The host decides how often a Stop hook sends the agent back. What it puts in the thread, Claude gets.
    @Test func aSecondSendBackInOneTurnReachesClaude() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        record
        for id in first second; do
          echo '{"type":"control_request","request_id":"'$id'","request":{"subtype":"hook_callback","callback_id":"Stop","input":{"hook_event_name":"Stop","stop_hook_active":'$([ $id = first ] && echo false || echo true)'}}}'
          record
        done
        echo '{"type":"result","is_error":false}'
        """#)
        try f.adapter.receive(["type": "set_settle_gate", "enabled": true])
        try f.adapter.receive(["type": "prompt", "message": "go"])
        for (index, text) in ["run the tests", "helper report"].enumerated() {
            let rows: [Frame] = [["customType": "shepherd-child", "display": false, "content": text]]
            try await f.answer(f.event("settle_gate_request", index: index), ["continue": true, "messages": rows])
        }
        try await f.event("agent_settled")
        let replies = try f.read("received").compactMap { ($0["response"] as? Frame)?["response"] as? [String: String] }
        #expect(replies == [["decision": "block", "reason": "run the tests"], ["decision": "block", "reason": "helper report"]])
    }

    /// Claude Code compacts on its own; the host's hooks hear of it and the thread's conversation is left alone.
    @Test func aCompactionIsToldToTheHostsHooksAndNothingWaits() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        record
        for name in PreCompact PostCompact; do
          echo '{"type":"control_request","request_id":"'$name'","request":{"subtype":"hook_callback","callback_id":"'$name'","input":{"hook_event_name":"'$name'","trigger":"auto"}}}'
          record
        done
        echo '{"type":"result","is_error":false}'
        """#)
        try f.adapter.receive(["type": "set_settle_gate", "enabled": true])
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        let told = try f.events("compaction_hook_request")
        #expect(told.compactMap { $0["phase"] as? String } == ["start", "end"])
        #expect(told.compactMap { $0["trigger"] as? String } == ["auto", "auto"])
        #expect(try f.events("compaction_start").isEmpty)
    }

    /// The host hides a goal's tools while no goal runs.
    @Test func claudeIsNotOfferedTheToolsTheHostHides() throws {
        let relay = ClaudeToolRelay { _ in }
        let adapter = try ClaudeAdapter(["--model", "sonnet", "--session", scratch.make().appendingPathComponent("messages.jsonl").path], relay: relay)
        func offered() -> [String] { relay.offered.compactMap { $0["name"] as? String } }
        let tools: [Frame] = ["ask_user", "goal_finish"].map { ["name": $0, "description": "", "parameters": ["type": "object"]] }
        try adapter.receive(["type": "register_tools", "tools": tools])
        try adapter.receive(["type": "set_hidden_tools", "names": ["goal_finish"]])
        #expect(offered() == ["ask_user"])
        try adapter.receive(["type": "set_hidden_tools", "names": [String]()])
        #expect(offered() == ["ask_user", "goal_finish"])
    }

    /// Claude Code runs calls side by side only for tools marked read-only, so the ones that only look are, and no other is.
    @Test func claudeIsToldWhichToolsOnlyLook() throws {
        let relay = ClaudeToolRelay { _ in }
        let names = ["agent_list", "agent_wait", "agent_read", "agent_spawn", "shepherd_child_result", "terminal_run"]
        relay.register(names.map { ["name": $0, "description": "", "parameters": ["type": "object"]] })
        let marked = relay.offered.filter { ($0["annotations"] as? [String: Bool]) == ["readOnlyHint": true] }
        #expect(marked.compactMap { $0["name"] as? String } == ["agent_list", "agent_wait", "agent_read"])
        #expect(relay.offered.filter { $0["annotations"] == nil }.count == 3)
    }

    /// A renamed tool would lose its mark without a word: every name is one Shepherd offers.
    @Test func everyReadOnlyToolExists() {
        let threads = ShepherdTools.available(environment: ["SHEPHERD_DESIGN_TOOLS": "1"], computerUseTools: [])
        let designs = ShepherdTools.available(environment: ["SHEPHERD_DESIGN_ID": "D"], computerUseTools: [])
        let known = Set((threads + designs + HostChildren.toolList).map(\.name))
        #expect(ClaudeToolRelay.readOnly.subtracting(known).isEmpty)
    }

    @Test func inputGateHandlesOrAddsContextBeforeLaunch() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"result","is_error":false}'
        """#)
        try f.adapter.receive(["type": "register_commands", "commands": [["name": "goal", "description": "Set a goal"]]])
        try f.adapter.receive(["type": "get_commands"])
        let data = try #require(try f.events("response").last?["data"] as? Frame)
        #expect((data["commands"] as? [Frame])?.first?["name"] as? String == "goal")
        try f.adapter.receive(["type": "set_input_gate", "enabled": true])
        try f.adapter.receive(["type": "prompt", "message": "skip"])
        let request = try await f.event("input_gate_request")
        #expect(request["text"] as? String == "skip")
        #expect(request["isStreaming"] as? Bool == false)
        let note: Frame = ["customType": "shepherd.hook", "content": "display only", "display": true, "context": false]
        try f.answer(request, ["action": "handled", "messages": [note]])
        try await f.event("agent_settled")
        #expect(try f.events("agent_start").count == 1)
        #expect(try f.events("agent_end").count == 1)
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent("received").path))
        try f.adapter.receive(["type": "prompt", "message": "go"])
        let context: Frame = ["customType": "shepherd-child", "content": "report", "display": false]
        try await f.answer(f.event("input_gate_request", index: 1), ["action": "continue", "messages": [note, context]])
        try await f.event("agent_settled", index: 1)
        let user = try #require(try f.read("received").first?["message"] as? Frame)
        #expect((user["content"] as? [Frame])?.first?["text"] as? String == "report\ngo")
        #expect(try f.read("messages.jsonl").compactMap { $0["role"] as? String } == ["custom", "custom", "custom", "user"])
    }

    @Test func abortWhileInputGateIsPendingNeverLaunchesClaude() async throws {
        let f = try GateFixture(scratch.make(), script: "record")
        try f.adapter.receive(["type": "set_input_gate", "enabled": true])
        try f.adapter.receive(["type": "prompt", "message": "stop this"])
        let request = try await f.event("input_gate_request")
        try f.adapter.receive(["type": "abort"])
        try await f.event("agent_settled")
        try f.answer(request, ["action": "continue"])
        try f.adapter.receive(["type": "get_state"])
        let state = try #require(try f.events("response").last?["data"] as? Frame)
        #expect(state["isStreaming"] as? Bool == false)
        #expect(try f.read("messages.jsonl").isEmpty)
    }

    /// Stop must not lose a steer the CLI was never seen to read: the host takes it back with `clear_queue`.
    @Test func stopGivesBackSteeringClaudeNeverRead() async throws {
        let f = try GateFixture(scratch.make(), script: """
        record
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"one","name":"Read","input":{}}]}}'
        record
        exec sleep 30
        """)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("tool_execution_start")
        try f.adapter.receive(["type": "prompt", "message": "use tabs", "streamingBehavior": "steer"])
        try f.adapter.receive(["type": "clear_queue"])
        try f.adapter.receive(["type": "abort"])
        try await f.event("agent_settled")
        try f.adapter.receive(["type": "clear_queue"])
        try f.adapter.receive(["type": "clear_queue"])
        let cleared = try f.events("response").filter { $0["command"] as? String == "clear_queue" }
            .map { ($0["data"] as? Frame)?["steering"] as? [String] }
        #expect(cleared == [[], ["use tabs"], []])
        // A person's Stop is no failed run for a Notification hook.
        #expect(try f.events("agent_end").allSatisfy { $0["messages"] == nil })
    }

    /// Hook rows and helper reports that arrive mid-turn are never the person's queued messages.
    @Test func stopKeepsReportsInTheThreadAndOutOfTheQueue() async throws {
        let f = try GateFixture(scratch.make(), script: """
        record
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"one","name":"Read","input":{}}]}}'
        exec sleep 30
        """)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("tool_execution_start")
        try f.adapter.receive(["type": "custom_message", "customType": "shepherd.hook", "display": true, "content": "Hook ran: lint"])
        try f.adapter.receive(["type": "custom_message", "triggerTurn": true, "customType": "shepherd-child", "display": false, "content": "report"])
        try f.adapter.receive(["type": "prompt", "message": "then commit", "streamingBehavior": "followUp"])
        #expect(try await f.event("queue_update")["followUp"] as? [String] == ["then commit"])
        try f.adapter.receive(["type": "clear_queue"])
        let cleared = try #require(try f.events("response").last { $0["command"] as? String == "clear_queue" }?["data"] as? Frame)
        #expect(cleared["followUp"] as? [String] == ["then commit"])
        try f.adapter.receive(["type": "abort"])
        try await f.event("agent_settled")
        let rows = try f.read("messages.jsonl")
        #expect(rows.compactMap { $0["customType"] as? String } == ["shepherd.hook", "shepherd-child"])
        #expect(rows.filter { $0["role"] as? String == "user" }.count == 1)
        #expect(try f.events("agent_start").count == 1, "a report starts no turn after a Stop")
    }

    /// A tool hook's rows belong beside their call, and one the model reads is still its to read in the next turn.
    @Test func aHooksRowJoinsTheThreadBesideItsCall() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"one","name":"Read","input":{}}]}}'
        while [ ! -f go ]; do sleep 0.02; done
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"one","content":"read"}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"done"}]}}'
        echo '{"type":"result","is_error":false}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("tool_execution_start")
        try f.adapter.receive(["type": "custom_message", "customType": "shepherd.hook", "context": true, "display": true, "content": "Hook ran: lint"])
        try Data().write(to: f.root.appendingPathComponent("go"))
        try await f.event("agent_settled")
        let rows = try f.read("messages.jsonl")
        #expect(rows.compactMap { $0["role"] as? String } == ["user", "assistant", "custom", "toolResult", "assistant"])
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("received"))
        try f.adapter.receive(["type": "prompt", "message": "go on"])
        try await eventually("the next turn") { try f.events("agent_settled").count == 2 }
        #expect(try String(contentsOf: f.root.appendingPathComponent("received"), encoding: .utf8).contains("Hook ran: lint"))
    }

    /// A move gives an idle thread's held helper result to Claude Code as context: it joins the conversation, which then
    /// moves with it, and starts no turn.
    @Test func aHeldHelperResultJoinsTheIdleConversationWithoutATurn() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"result","is_error":false}'
        """#)
        try f.adapter.receive(["type": "custom_message", "triggerTurn": false, "deliverAs": "followUp", "customType": "shepherd-child",
                               "display": false, "content": "the helper found it"])
        #expect(try f.events("response").last?["success"] as? Bool == true)
        #expect(try f.events("agent_start").isEmpty)
        #expect(try f.read("messages.jsonl").compactMap { $0["customType"] as? String } == ["shepherd-child"])
        // Without a move, Claude reads it with the person's next message.
        try f.adapter.receive(["type": "prompt", "message": "go on"])
        try await f.event("agent_settled")
        #expect(try String(contentsOf: f.root.appendingPathComponent("received"), encoding: .utf8).contains("the helper found it"))
    }

    @Test func failedHelperTurnSkipsInputButSettlesGoal() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        record
        echo '{"type":"result","is_error":true}'
        """#)
        try f.adapter.receive(["type": "set_input_gate", "enabled": true])
        try f.adapter.receive(["type": "set_settle_gate", "enabled": true])
        try f.adapter.receive(["type": "custom_message", "triggerTurn": true, "customType": "shepherd-child", "content": "report"])
        let stop = try await f.event("settle_gate_request")
        #expect(stop["outcome"] as? String == "error")
        #expect(try f.events("input_gate_request").isEmpty)
        #expect(try f.events("agent_settled").isEmpty)
        try f.answer(stop, ["continue": false, "messages": []])
        try await f.event("agent_settled")
        // Failed-run Notification hooks read the reply from here.
        let reply = try #require((try f.events("agent_end").last?["messages"] as? [Frame])?.first)
        #expect(reply["stopReason"] as? String == "error")
    }

    @Test func missingHostAnswerDeniesToolAndLateAnswerIsIgnored() async throws {
        let f = try GateFixture(scratch.make(), timeout: 0.1, script: #"""
        record
        record
        echo '{"type":"control_request","request_id":"slow","request":{"subtype":"hook_callback","callback_id":"PreToolUse","input":{"hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{},"tool_use_id":"one"}}}'
        record
        echo '{"type":"control_request","request_id":"post","request":{"subtype":"hook_callback","callback_id":"PostToolUse","input":{"hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{},"tool_response":"secret","tool_use_id":"one"}}}'
        record
        echo '{"type":"result","is_error":false}'
        """#)
        try f.adapter.receive(["type": "set_tool_gate", "enabled": true, "results": true])
        try f.adapter.receive(["type": "set_input_gate", "enabled": true])
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        let received = try f.read("received")
        // Claude Code is told to block a PreToolUse call itself if its callback fails.
        let hooks = try #require((received.first?["request"] as? Frame)?["hooks"] as? Frame)
        #expect(((hooks["PreToolUse"] as? [Frame])?.first)?["onFailure"] as? String == "block")
        let replies = received.compactMap { $0["response"] as? Frame }
        let pre = try #require((replies.first { $0["request_id"] as? String == "slow" }?["response"] as? Frame)?["hookSpecificOutput"] as? Frame)
        #expect(pre["permissionDecision"] as? String == "deny")
        #expect((pre["permissionDecisionReason"] as? String)?.contains("didn't answer") == true)
        let post = try #require((replies.first { $0["request_id"] as? String == "post" }?["response"] as? Frame)?["hookSpecificOutput"] as? Frame)
        #expect((post["updatedToolOutput"] as? String)?.contains("wasn't reviewed") == true)
        #expect((post["updatedToolOutput"] as? String)?.hasSuffix("secret") == true)
        // The prompt still ran, and the thread says the input hook added nothing.
        #expect(try f.read("messages.jsonl").contains { $0["customType"] as? String == "shepherd.hook.timeout" })
        // A late allow or deny has no owner and sends nothing to Claude Code.
        let count = f.frames.withValue { $0.count }
        try await f.answer(f.event("tool_gate_request"), ["action": "allow", "arguments": ["path": "x"]])
        try await f.answer(f.event("tool_result_request"), ["content": "reviewed"])
        #expect(f.frames.withValue { $0.count } == count)
        #expect(try f.read("received").count == received.count)
    }

    /// A moved conversation reaches Claude as text: from its newest compaction on, with no picture's data. The thread keeps all of it.
    @Test func aMovedConversationIsTextSinceItsCompaction() throws {
        let root = try scratch.make()
        let file = root.appendingPathComponent("messages.jsonl"), seed = root.appendingPathComponent("handoff.json")
        try #"""
        {"version":1,"messages":[
          {"role":"user","content":[{"type":"text","text":"before the summary"}],"timestamp":1},
          {"role":"user","content":[{"type":"text","text":"kept words"},{"type":"image","mimeType":"image/png","data":"iVBORw0KGgo"}],"timestamp":2},
          {"role":"compactionSummary","summary":"what came first","keptMessages":1,"timestamp":3},
          {"role":"user","content":[{"type":"text","text":"after the summary"}],"timestamp":4}]}
        """#.write(to: seed, atomically: true, encoding: .utf8)
        _ = try ClaudeAdapter(["--model", "sonnet", "--session", file.path, "--seed-history", seed.path], relay: ClaudeToolRelay { _ in })
        let binding = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: root.appendingPathComponent("native.json")))
        let context = try #require(binding["context"])
        for text in ["what came first", "kept words", "[image]", "after the summary"] { #expect(context.contains(text)) }
        #expect(!context.contains("before the summary") && !context.contains("iVBOR"))
        let saved = try String(contentsOf: file, encoding: .utf8)
        #expect(saved.contains("before the summary") && saved.contains("iVBORw0KGgo"))
    }

    /// Retry only a pre-work rejection. A second refusal remains recoverable and a completed
    /// tool is never repeated, even when Claude's final result says the prompt was too long.
    @Test(arguments: ["accepted", "refused", "worked", "tiny"])
    func aCompactedHandoverReplacesTheOneClaudeRefused(outcome: String) async throws {
        let root = try scratch.make()
        let cli = root.appendingPathComponent("fixture-cli"), file = root.appendingPathComponent("messages.jsonl")
        let native = root.appendingPathComponent("native.json"), seed = root.appendingPathComponent("handoff.json")
        try PiHome.write(Data(#"""
        #!/bin/sh
        IFS= read -r request
        echo '{"type":"system","subtype":"init","session_id":"12345678-1234-4123-8123-123456789102"}'
        printf '%s\n' "$request" >> attempts
        if [ "\#(outcome)" = worked ]; then
            echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"c","name":"Read","input":{}}]}}'
            echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"c","content":"done"}]}}'
        elif [ "\#(outcome)" = accepted ] && [ -f ran ]; then
            echo '{"type":"result","is_error":false}'
            exit 0
        fi
        touch ran
        echo '{"type":"result","is_error":true,"result":"Prompt is too long"}'
        """#.utf8), to: cli, mode: 0o700)
        func binding() throws -> [String: String] { try JSONDecoder().decode([String: String].self, from: Data(contentsOf: native)) }
        let frames = Locked<[String]>([])
        let arguments = ["--model", "sonnet", "--session", file.path, "--instructions", cli.path, "--executable", cli.path,
                         "--workspace", root.path, "--tools", "Read", "--mcp-config", root.appendingPathComponent("mcp.json").path,
                         "--seed-history", seed.path]
        let padding = outcome == "tiny" ? "" : String(repeating: " logs", count: 2000)
        try #"{"version":1,"messages":[{"role":"user","content":[{"type":"text","text":"a very long talk\#(padding)"}],"timestamp":1}]}"#
            .write(to: seed, atomically: true, encoding: .utf8)
        let adapter = try ClaudeAdapter(arguments, relay: ClaudeToolRelay { data in frames.withValue { $0.append(String(decoding: data, as: UTF8.self)) } })
        try adapter.receive(["type": "prompt", "message": "go on"])
        try await eventually("the turn to settle") { frames.withValue { $0.contains { $0.contains("agent_settled") } } }
        let attempts = try String(contentsOf: root.appendingPathComponent("attempts"), encoding: .utf8).split(separator: "\n")
        let retries = outcome == "accepted" || outcome == "refused"
        #expect(attempts.count == (retries ? 2 : 1))
        #expect(attempts.allSatisfy { $0.contains("go on") && $0.contains("a very long talk") })
        if retries {
            let original = try #require(attempts.first)
            let retry = try #require(attempts.last)
            #expect(retry.contains("Local excerpts") && retry.utf8.count < original.utf8.count)
        }
        let events = frames.withValue { $0 }
        #expect(events.filter { $0.contains("agent_start") }.count == 1)
        #expect(events.filter { $0.contains("agent_end") }.count == 1)
        #expect(!events.contains { $0.contains("Pi or Kestrel") || $0.contains("usage limits") })
        let transcript = try String(contentsOf: file, encoding: .utf8)
        #expect(transcript.components(separatedBy: "go on").count == 2)
        if outcome == "accepted" {
            #expect(try binding()["refused"] == nil && binding()["context"] == nil)
            #expect(!events.contains { $0.contains("errorMessage") })
            return
        }
        if outcome == "tiny" {
            #expect(events.contains { $0.contains("No smaller handoff was available") })
            #expect(!events.contains { $0.contains("Retrying once") })
        } else {
            #expect(events.contains { $0.contains("Claude Code rejected the context. Check") })
        }
        #expect(try binding()["context"]?.contains("a very long talk") == true && binding()["id"] != nil && binding()["refused"] != nil)

        let later = Date().timeIntervalSince1970 * 1000 + 60_000
        try #"{"version":1,"messages":[{"role":"compactionSummary","summary":"the short of it","timestamp":\#(later)}],"context":[{"role":"compactionSummary","summary":"the short of it"}],"whole":true}"#
            .write(to: seed, atomically: true, encoding: .utf8)
        _ = try ClaudeAdapter(arguments, relay: ClaudeToolRelay { _ in })
        let context = try #require(try binding()["context"])
        #expect(context.contains("the short of it") && !context.contains("a very long talk"))
        #expect(try binding()["id"] == nil && binding()["refused"] == nil)
    }

    /// A resumed session's `total_cost_usd` includes what it cost before, so the thread adds only what it hasn't
    /// counted. `get_session_cost` says, rounded, what the process starts with.
    @Test(arguments: [
        // saved thread cost, how much of the session it counted, what the CLI says it starts with, result, thread cost
        CostCase("an earlier total nobody kept", thread: 5, counted: nil, says: "$4.0000", total: 5, expected: 6),
        CostCase("an exact total behind a rounded one", thread: 1.23456, counted: "1.23456", says: "$1.23", total: 1.5, expected: 1.5),
        CostCase("a stopped turn never counted", thread: 3, counted: "3", says: "$3.5000", total: 4, expected: 4),
        CostCase("a killed process that didn't save its total", thread: 3, counted: "3", says: "$2.0000", total: 2.5, expected: 3.5),
        CostCase("no answer about a total nobody kept", thread: 5, counted: nil, says: nil, total: 9, expected: 5),
        CostCase("no answer about a kept total", thread: 4, counted: "4", says: nil, total: 4.5, expected: 4.5),
    ])
    func aResumedSessionAddsOnlyWhatTheThreadHasNotCounted(_ c: CostCase) async throws {
        let answer = c.says.map { #"{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-cost","response":{"text":"Estimated cost:        \#($0)\nTotal duration (API):  0s"}}}"# }
            ?? #"{"type":"control_response","response":{"subtype":"error","request_id":"shepherd-cost","error":"unknown"}}"#
        let root = try scratch.make()
        let id = "12345678-1234-4123-8123-123456789103"
        var binding = ["id": id]
        binding["counted"] = c.counted
        try JSONEncoder().encode(binding).write(to: root.appendingPathComponent("native.json"))
        try JSONSerialization.data(withJSONObject: ["cost": c.thread]).write(to: root.appendingPathComponent("usage.json"))
        try answer.write(to: root.appendingPathComponent("answer"), atomically: true, encoding: .utf8)
        let f = try GateFixture(root, script: #"""
        record
        cat answer; echo
        record
        echo '{"type":"result","is_error":false,"total_cost_usd":\#(c.total)}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("agent_settled")
        #expect(try f.read("received").first?["request"] as? [String: String] == ["subtype": "get_session_cost"])
        try f.adapter.receive(["type": "get_session_stats"])
        let cost = try #require((try f.events("response").last?["data"] as? Frame)?["cost"] as? Double)
        #expect(abs(cost - c.expected) < 0.000001, "\(cost)")
    }

    struct CostCase: Sendable, CustomTestStringConvertible {
        let testDescription: String
        let thread: Double, counted: String?, says: String?, total: Double, expected: Double

        init(_ name: String, thread: Double, counted: String?, says: String?, total: Double, expected: Double) {
            (testDescription, self.thread, self.counted, self.says, self.total, self.expected) = (name, thread, counted, says, total, expected)
        }
    }

    /// A handover that replaces the conversation starts a new Claude Code session, which counts from nothing; one
    /// that only adds what another harness answered resumes the old session.
    @Test(arguments: [true, false])
    func aHandedOverThreadAddsOnlyWhatClaudeCodeAdds(whole: Bool) async throws {
        let root = try scratch.make()
        try JSONEncoder().encode(["id": "12345678-1234-4123-8123-123456789104", "counted": "2"]).write(to: root.appendingPathComponent("native.json"))
        try JSONSerialization.data(withJSONObject: ["cost": 7]).write(to: root.appendingPathComponent("usage.json"))
        try Data((#"{"role":"user","content":[{"type":"text","text":"here"}],"timestamp":0.5}"# + "\n").utf8)
            .write(to: root.appendingPathComponent("messages.jsonl"))
        try #"{"version":1,"messages":[{"role":"user","content":[{"type":"text","text":"elsewhere"}],"timestamp":1}],"context":[],"whole":\#(whole)}"#
            .write(to: root.appendingPathComponent("handoff.json"), atomically: true, encoding: .utf8)
        let cli = root.appendingPathComponent("fixture-cli")
        try PiHome.write(Data(#"""
        #!/bin/sh
        IFS= read -r request
        case "$request" in *get_session_cost*)
            echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-cost","response":{"text":"Estimated cost: $2.00"}}}'
            IFS= read -r request ;;
        esac
        case " $* " in *" --resume "*) echo '{"type":"result","is_error":false,"total_cost_usd":3}' ;;
        *) echo '{"type":"result","is_error":false,"total_cost_usd":1}' ;;
        esac
        """#.utf8), to: cli, mode: 0o700)
        let frames = Locked<[Data]>([])
        let adapter = try ClaudeAdapter(["--model", "sonnet", "--session", root.appendingPathComponent("messages.jsonl").path,
                                         "--instructions", cli.path, "--executable", cli.path, "--workspace", root.path,
                                         "--tools", "Read", "--mcp-config", root.appendingPathComponent("mcp.json").path,
                                         "--seed-history", root.appendingPathComponent("handoff.json").path],
                                        relay: ClaudeToolRelay { data in frames.withValue { $0.append(data) } })
        try adapter.receive(["type": "prompt", "message": "go on"])
        try await eventually("Claude Code settled") {
            frames.withValue { $0.contains { String(decoding: $0, as: UTF8.self).contains("agent_settled") } }
        }
        try adapter.receive(["type": "get_session_stats"])
        let last = try #require(frames.withValue { $0.last })
        let stats = try #require((JSONSerialization.jsonObject(with: last) as? Frame)?["data"] as? Frame)
        #expect(stats["cost"] as? Double == 8, "one more either way")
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
        total=0.03
        if test -f sent; then
            case " $* " in *" --resume 12345678-1234-4123-8123-123456789101 "*) ;; *) exit 2 ;; esac
            case "$request" in *get_session_cost*) ;; *) exit 5 ;; esac
            echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-cost","response":{"text":"Estimated cost:        $0.0300"}}}'
            IFS= read -r request
            total=0.06
            case "$request" in *"previous text"*) exit 3 ;; esac
        else
            case "$request" in *"previous text"*) ;; *) exit 4 ;; esac
        fi
        touch sent
        echo '{"type":"system","subtype":"init","session_id":"12345678-1234-4123-8123-123456789101"}'
        echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"call1","name":"Read","input":{"file_path":"docs/SKILL.md"}}]}}'
        echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"call1","content":"Instructions"}]}}'
        echo '{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg_1"}}}'
        echo '{"type":"stream_event","event":{"index":0,"delta":{"type":"text_delta","text":"answer"}}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"answer"}],"usage":{"input_tokens":5,"cache_read_input_tokens":4,"output_tokens":2}}}'
        echo '{"type":"result","is_error":false,"total_cost_usd":'"$total"',"modelUsage":{"sonnet":{"contextWindow":200000}},"usage":{"input_tokens":11,"output_tokens":2,"cache_read_input_tokens":4}}'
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
            let timing = try #require(results.first { $0["type"] as? String == "response_timing" })
            #expect(timing["mark"] as? String == "firstEvent" && (timing["at"] as? Double ?? 0) > 0)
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

    @Test func adapterRecoversInterruptedTurnWithToolWarningAndRespectsStop() async throws {
        let root = try scratch.make()
        let file = root.appendingPathComponent("messages.jsonl")
        let promptLog = root.appendingPathComponent("resumed-prompt.txt")
        let cli = root.appendingPathComponent("cli")
        let native = "11111111-1111-1111-1111-111111111111"
        let fixture = #"""
        #!/bin/sh
        set -eu
        IFS= read -r first
        case " $* " in
          *" --resume NATIVE "*)
            IFS= read -r second
            printf '%s' "$second" > "PROMPTLOG"
            echo '{"type":"system","subtype":"init","session_id":"NATIVE"}'
            echo '{"type":"assistant","message":{"content":[{"type":"text","text":"checked and finished"}]}}'
            echo '{"type":"result","is_error":false,"result":"checked and finished"}'
            ;;
          *)
            echo '{"type":"system","subtype":"init","session_id":"NATIVE"}'
            echo '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"call_1","name":"Bash","input":{"command":"npm run migrate"}}]}}'
            exit 1
            ;;
        esac
        """#
            .replacingOccurrences(of: "NATIVE", with: native)
            .replacingOccurrences(of: "PROMPTLOG", with: promptLog.path)
        try PiHome.write(Data(fixture.utf8), to: cli, mode: 0o700)
        let args = ["--model", "sonnet", "--session", file.path, "--instructions", cli.path,
                    "--executable", cli.path, "--workspace", root.path, "--tools", "default",
                    "--mcp-config", root.appendingPathComponent("mcp.json").path]

        // 1. First adapter starts a turn, records an in-flight Bash tool, and loses the CLI mid-turn.
        let lost = Locked<Bool>(false)
        do {
            let frames = Locked<[Data]>([])
            let relay = ClaudeToolRelay { data in frames.withValue { $0.append(data) } }
            let adapter = try ClaudeAdapter(args, relay: relay)
            adapter.onCLILost = { lost.withValue { $0 = true } }
            try adapter.receive(["type": "prompt", "message": "run migration"])
            try await eventually("CLI crash noticed") { lost.withValue { $0 } }
        }

        // 2. Restarted adapter offers recovery checkpoint, resumes with tool warning, and settles.
        let frames = Locked<[Data]>([])
        let relay = ClaudeToolRelay { data in frames.withValue { $0.append(data) } }
        let recovered = try ClaudeAdapter(args, relay: relay)
        try recovered.receive(["type": "get_restart_recovery", "id": "r1"])
        let checkpointFrame = try frames.withValue { $0 }.compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }.first { $0["id"] as? String == "r1" }
        let checkpoint = try #require((checkpointFrame?["data"] as? [String: Any])?["checkpoint"] as? [String: Any])
        let token = try #require(checkpoint["token"] as? String)
        #expect((checkpoint["fence"] as? String)?.isEmpty == false)

        let opID = UUID().uuidString.lowercased()
        try recovered.receive(["type": "get_recovery_operation", "id": "r2", "operationID": opID])
        let beforeOp = try frames.withValue { $0 }.compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }.first { $0["id"] as? String == "r2" }
        #expect((beforeOp?["data"] as? [String: Any])?["receipt"] is NSNull)

        try recovered.receive(["type": "resume_session", "id": "r3", "token": token, "operationID": opID])
        try await eventually("recovered turn settled") {
            frames.withValue { $0.contains(where: { String(decoding: $0, as: UTF8.self).contains("agent_settled") }) }
        }
        let sentPrompt = try String(contentsOf: promptLog, encoding: .utf8)
        #expect(sentPrompt.contains("npm run migrate"))
        #expect(sentPrompt.contains("Do not blindly repeat a half-finished command"))

        try recovered.receive(["type": "get_recovery_operation", "id": "r4", "operationID": opID])
        let afterOp = try frames.withValue { $0 }.compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }.first { $0["id"] as? String == "r4" }
        let receipt = try #require((afterOp?["data"] as? [String: Any])?["receipt"] as? [String: Any])
        #expect(receipt["state"] as? String == "settled")

        try recovered.receive(["type": "get_restart_recovery", "id": "r5"])
        let doneFrame = try frames.withValue { $0 }.compactMap {
            try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
        }.first { $0["id"] as? String == "r5" }
        #expect((doneFrame?["data"] as? [String: Any])?["refusal"] as? String == "recovery_completed")
    }

    @Test func adapterSetsTwoHourBashMaxWithoutRaisingDefaultTimeout() async throws {
        let root = try scratch.make()
        let file = root.appendingPathComponent("messages.jsonl")
        let envLog = root.appendingPathComponent("env.txt")
        let cli = root.appendingPathComponent("cli")
        let fixture = #"""
        #!/bin/sh
        set -eu
        IFS= read -r _
        printf 'MAX=%s\nDEFAULT=%s\n' "${BASH_MAX_TIMEOUT_MS:-UNSET}" "${BASH_DEFAULT_TIMEOUT_MS:-UNSET}" > "ENVLOG"
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"ok"}]}}'
        echo '{"type":"result","is_error":false,"result":"ok"}'
        """#.replacingOccurrences(of: "ENVLOG", with: envLog.path)
        try PiHome.write(Data(fixture.utf8), to: cli, mode: 0o700)
        let args = ["--model", "sonnet", "--session", file.path, "--instructions", cli.path,
                    "--executable", cli.path, "--workspace", root.path, "--tools", "default",
                    "--mcp-config", root.appendingPathComponent("mcp.json").path]
        let frames = Locked<[Data]>([])
        let relay = ClaudeToolRelay { data in frames.withValue { $0.append(data) } }
        let adapter = try ClaudeAdapter(args, relay: relay)
        try adapter.receive(["type": "prompt", "message": "check env"])
        try await eventually("turn settled") {
            frames.withValue { $0.contains(where: { String(decoding: $0, as: UTF8.self).contains("agent_settled") }) }
        }
        let recorded = try String(contentsOf: envLog, encoding: .utf8)
        #expect(recorded.contains("MAX=7200000"))
        #expect(recorded.contains("DEFAULT=UNSET"))
    }

    /// Overlapping calls with a follow-up sent mid-turn, through a scripted CLI: the calls start in order and end in
    /// reverse, the follow-up rides stdin, and the reopened transcript reads replies, results in completion order,
    /// then the follow-up's turn.
    @Test func overlappingCallsWithAFollowUpReadTheSameLiveAndReopened() async throws {
        let f = try GateFixture(scratch.make(), script: #"""
        record
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Starting extract."},{"type":"tool_use","id":"a","name":"Bash","input":{"command":"python3 extract.py"}}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Working on it."},{"type":"tool_use","id":"b","name":"Bash","input":{"command":"ls -la"}}]}}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Render"}]}'
        while [ ! -f go ]; do sleep 0.02; done
        printf '%s\n' '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"b","content":[{"type":"text","text":"total 8\nb-marker"}]},{"type":"tool_result","tool_use_id":"a","content":[{"type":"text","text":"extracted\na-marker"}]}]}}'
        echo '{"type":"result","is_error":false}'
        record
        echo '{"type":"user","isReplay":true,"message":{"role":"user","content":[{"type":"text","text":"and tests"}]}}'
        echo '{"type":"assistant","message":{"content":[{"type":"text","text":"Noted."}]}}'
        echo '{"type":"system","subtype":"background_tasks_changed","tasks":[]}'
        echo '{"type":"result","is_error":false}'
        echo '{"type":"system","subtype":"session_state_changed","state":"idle"}'
        record
        echo '{"type":"control_response","response":{"subtype":"success","request_id":"shepherd-context","response":{}}}'
        """#)
        try f.adapter.receive(["type": "prompt", "message": "go"])
        try await f.event("tool_execution_start", index: 1)
        try f.adapter.receive(["type": "prompt", "message": "and tests", "streamingBehavior": "followUp"])
        try Data().write(to: f.root.appendingPathComponent("go"))
        try await f.event("agent_settled")
        // Live: starts in start order, ends in completion order; the follow-up queues, then rides stdin over.
        #expect(try f.events("tool_execution_start").map { $0["toolCallId"] as? String } == ["a", "b"])
        #expect(try f.events("tool_execution_end").map { $0["toolCallId"] as? String } == ["b", "a"])
        #expect(try f.events("agent_start").count == 1, "one CLI run: the follow-up rides stdin, not a respawn")
        #expect(try f.events("queue_update").contains { ($0["followUp"] as? [String])?.contains("and tests") == true })
        #expect(try String(contentsOf: f.root.appendingPathComponent("received"), encoding: .utf8).contains("and tests"))
        // Reopened: the transcript reads the replies, the results in completion order, then the follow-up's turn.
        let rows = try f.read("messages.jsonl")
        #expect(rows.map { $0["role"] as? String } == ["user", "assistant", "assistant", "toolResult", "toolResult", "user", "assistant"])
        let results = rows.filter { $0["role"] as? String == "toolResult" }
        #expect(results.map { $0["toolCallId"] as? String } == ["b", "a"])
        #expect(results.compactMap { (($0["content"] as? [Frame])?.first?["text"] as? String) } == ["total 8\nb-marker", "extracted\na-marker"])
        let messages = try JSONDecoder().decode([RPCMessage].self, from: JSONSerialization.data(withJSONObject: rows))
        let reopened = RPCThreadState.projectHistory(messages)
        #expect(reopened.filter { $0.role == "toolResult" }.map(\.toolCallID) == ["b", "a"])
        #expect(reopened.filter { $0.role == "toolResult" }.map(\.entryID) == ["t:b", "t:a"])
        let presentation = nativeTurnPresentation(reopened, live: false)
        let prose = presentation.items.compactMap { if case .prose(_, let text, _) = $0 { text } else { nil } }
        #expect(prose == ["Starting extract.", "Working on it.", "Noted."])
        let calls = presentation.items.flatMap { item -> [String] in
            if case .activity(_, let bursts) = item { bursts.flatMap(\.calls).map { "\($0.id)\n\($0.output)" } } else { [] }
        }
        #expect(calls == ["b\ntotal 8\nb-marker", "a\nextracted\na-marker"])
    }
}
