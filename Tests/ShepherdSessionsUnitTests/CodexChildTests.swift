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
