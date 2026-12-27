import Foundation
import ShepherdCore
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

/// Helpers on a `codex:` model (`MuseChildTests`): Codex's sandbox is all that limits them, and nothing they do asks.
struct CodexChildTests {
    private func plan(tools: [String], dir: URL = URL(fileURLWithPath: "/fixture/native-example")) -> ChildLauncher.Run {
        .init(id: "native-example", dir: dir, cwd: dir.path,
              engine: .codex, model: "openai/example", thinking: "low", tools: tools,
              systemPromptMode: "append", inheritProjectContext: true, skills: [], extensions: [],
              attempt: nil, seed: nil, ownedThread: nil)
    }

    @Test func unsupportedRestrictionsAreRefusedInCodexsName() {
        for tools in [[], ["read"], ChildProfiles.workerTools + ["design_read"]] {
            let failure = #expect(throws: ChildLauncher.Unavailable.self) { try ChildLauncher.codexReadOnly(plan(tools: tools)) }
            #expect(failure?.description.hasPrefix("Codex requires") == true)
        }
    }

    @Test func noHelperGetsFullAccessOrAsksOrTakesItsParentsKeysAndTools() throws {
        let directory = try makeScratchDirectory("codex-child")
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("Find evidence.".utf8).write(to: directory.appendingPathComponent("prompt.md"))
        let found = CodexInstallation.Status.ready(version: "0.154.0", binary: URL(fileURLWithPath: "/fixture/bin/codex"))
        let home = directory.appendingPathComponent("codex")
        let launcher = ChildLauncher(
            codex: CodexHarness(home: home, discovery: CodexDiscovery(found: found)),
            instructionsDirectory: directory.appendingPathComponent("instructions"), userHome: directory.path,
            environment: ["PATH": "/usr/bin", "OPENAI_API_KEY": "no", "CODEX_HOME": "/fixture/theirs",
                          "SHEPHERD_CODEX_ACCESS": "full", "SHEPHERD_SOCKET": "parent.sock", "SHEPHERD_CODEX_MCP": "{}",
                          "SSH_AUTH_SOCK": "/fixture/agent", "HTTPS_PROXY": "http://proxy.fixture"])

        for (name, profile) in ChildProfiles.bundled {
            var run = plan(tools: profile.tools, dir: directory)
            for speed: ServiceTier? in [.fast, .standard, nil] {
                run.speed = speed
                let environment = try launcher.command(run).environment
                let config = try CodexConfiguration(environment: environment, cwd: directory.path)
                #expect(config.serviceTier == (speed ?? .standard))
                #expect(config.requiresFast == (speed == .fast))
                #expect(environment["SHEPHERD_CODEX_SERVICE_TIER"] == speed?.rawValue)
                #expect(environment["SHEPHERD_CODEX_MODEL"] == "example")
                #expect(environment["SHEPHERD_CODEX_THINKING"] == "low")
                #expect(config.sandbox == (name == "worker" ? "workspace-write" : "read-only"))
            }
            let command = try launcher.command(plan(tools: profile.tools, dir: directory))
            let env = command.environment
            #expect(command.argv.last == "--codex-rpc")
            #expect(env["SHEPHERD_CODEX_ACCESS"] == (name == "worker" ? "restricted" : "readOnly"))
            #expect(env["SHEPHERD_CODEX_CHILD_DIR"] == directory.path)
            #expect(env["SHEPHERD_CODEX_MODEL"] == "example")
            for key in ["OPENAI_API_KEY", "CODEX_HOME", "SHEPHERD_SOCKET", "SHEPHERD_CODEX_MCP", KestrelLaunch.hostToolsKey, "SSH_AUTH_SOCK"] {
                #expect(env[key] == nil, "\(key)")
            }
            #expect(env["HTTPS_PROXY"] == "http://proxy.fixture")
            // What the adapter makes of it: no prompt, and never past the workspace.
            var configured = env
            configured["SHEPHERD_CODEX_ACCESS"] = name == "worker" ? "full" : env["SHEPHERD_CODEX_ACCESS"]
            let configuration = try CodexConfiguration(environment: configured, cwd: directory.path)
            #expect(configuration.approvalPolicy as? String == "never")
            #expect(configuration.sandbox == (name == "worker" ? "workspace-write" : "read-only"))
            #expect(!configuration.hostTools && configuration.mcpServers.isEmpty)
        }
    }

    @Test func kestrelHelperFastIsExcludedFailClosedHoweverOffered() throws {
        let dir = try makeScratchDirectory("kestrel-speed")
        defer { try? FileManager.default.removeItem(at: dir) }
        let launcher = ChildLauncher(kestrel: KestrelEngine(command: ["/fixture/kestrel"], home: dir),
                                     instructionsDirectory: dir, userHome: dir.path, environment: [:])
        var run = plan(tools: ["read"], dir: dir)
        run.engine = .kestrel
        run.model = "openai-codex/gpt-fixture"
        run.inheritProjectContext = false
        // Omitted and standard speeds still flow without a tier flag and without changing thinking or tools.
        for speed: ServiceTier? in [.standard, nil] {
            run.speed = speed
            let line = try launcher.command(run).argv.joined(separator: " ").replacingOccurrences(of: "'", with: "")
            #expect(line.contains("--model gpt-fixture"))
            #expect(line.contains("--thinking low"))
            #expect(!line.contains("--speed fast"))
            #expect(!line.contains("bash,edit"))
        }
        // Every Kestrel Fast route is excluded fail-closed: no account binding the host could verify, so no
        // provider check can authorize it.
        for model in ["openai-codex/gpt-fixture", "anthropic/fixture"] {
            run.speed = .fast
            run.model = model
            #expect(throws: ChildLauncher.Unavailable.self) { try launcher.command(run) }
        }
    }

    @Test func transcriptIsScopedToTheRun() {
        let run = plan(tools: ChildProfiles.workerTools)
        #expect(ChildLauncher.sessionFile(dir: run.dir, engine: run.engine).path == "/fixture/native-example/sessions/session.harness-transcript")
    }

    /// Codex keeps a compaction's summary to itself, so a forked helper still gets what came before it.
    @Test func aForkKeepsWhatCameBeforeACompactionCodexKeptToItself() {
        let messages: [[String: Any]] = [
            ["role": "user", "content": "before"],
            ["role": "compactionSummary", "summary": "Codex compacted the conversation.", "opaque": true],
            ["role": "user", "content": "after"],
        ]
        #expect(ChildFork.context(messages).compactMap { $0["content"] as? String } == ["before", "after"])
    }
}
