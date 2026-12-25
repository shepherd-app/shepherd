import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

/// `evals/surface.json` is what a Claude Code thread is given besides the project's files: its instructions, Shepherd's tools,
/// the tools it is refused and the script its commands run through. The evals (`evals/README.md`) run Claude Code on that file, so it
/// has to be what the app sends. `scripts/regenerate_golden.py eval-surface` rewrites it.
@Suite("Eval surface")
struct EvalSurfaceTests {
    private struct NoKeys: ClaudeAPIKeyStore {
        func read() -> String? { nil }
        func write(_ key: String?) throws {}
    }

    @Test func theEvalsRunOnWhatAClaudeThreadIsGiven() throws {
        let root = try makeScratchDirectory("eval-surface")
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let project = root.appendingPathComponent("project"), instructions = root.appendingPathComponent("instructions")
        for folder in [project.appendingPathComponent(".git"), instructions] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        // The evals fill these in with their own project's files.
        try Data("{{project}}".utf8).write(to: project.appendingPathComponent("AGENTS.md"))
        try Data("{{global}}".utf8).write(to: instructions.appendingPathComponent("AGENTS.md"))

        let agent = Agent(name: "Eval", spaceID: SpaceID(), tabID: TabID())
        var launch = AgentHarnessLaunch(model: "anthropic/default", thinking: nil, userHome: root.path, socketPath: "fixture",
                                        instructionsDirectory: instructions)
        var settings = AgentLaunchSettings()
        (settings.nativeSubagents, settings.designTool) = (true, true)
        launch.toolEnvironment = AgentHarnessLaunch.tools(for: agent, settings: settings, isAutomation: false, driver: nil)
        let command = try ClaudeHarness(support: root).command(for: agent, cwd: project.path, launch: launch,
                                                               executable: root.appendingPathComponent("fixture"), environment: [:])
        let written = root.appendingPathComponent("ClaudeCode/threads/\(agent.effectivePiSessionID)/instructions.md")
        // As ClaudeAdapter builds each turn's prompt: the AGENTS.md sections, read anew every turn, then the fixed file.
        let agents = KestrelLaunch.instructions(cwd: project.path, instructionsDirectory: instructions, userHome: root.path)
        let text = [agents, try String(contentsOf: written, encoding: .utf8)].filter { !$0.isEmpty }.joined(separator: "\n\n")
            .replacingOccurrences(of: project.path, with: "{{cwd}}")

        let features = KestrelFeatures(agentID: agent.id, sessionID: "eval", cwd: project.path, environment: command.env,
                                       userHome: root.path, stateDirectory: root, queue: .main)
        // As the host registers them for the thread (`SessionServer`).
        let list = (ShepherdTools.available(environment: command.env, computerUseTools: [])
            + HostChildren.tools(environment: command.env)).map(ShepherdHostTools.definition)
        let tools = features.offered(list + features.tools.filter { tool in !list.contains { $0.name == tool.name } })

        // The script Claude Code runs each command through, for a person who has git settings.
        let home = root.appendingPathComponent("home")
        try files.createDirectory(at: home, withIntermediateDirectories: true)
        try Data().write(to: home.appendingPathComponent(".gitconfig"))
        // Their PATH arrives as the app hands it on (`CommandEnvironment`).
        let person = ClaudePerson(home: home, shell: [CommandEnvironment.pathKey: "/person/bin"])
        let account = ClaudeAccount(executable: root.appendingPathComponent("fixture"), root: root.appendingPathComponent("ClaudeCode"),
                                    keys: NoKeys(), person: { person })
        let turn = try account.threadEnvironment()
        let script = try #require(turn["CLAUDE_CODE_SHELL_PREFIX"])
        let shell = try String(contentsOfFile: script, encoding: .utf8).replacingOccurrences(of: home.path, with: "{{home}}")

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        struct Tool: Encodable { var name: String, description: String, parameters: JSONValue }
        struct Surface: Encodable {
            var instructions: String, disallowedTools: [String], commandShell: String, path: String, tools: [Tool]
        }
        let surface = Surface(instructions: text, disallowedTools: ClaudeAdapter.disallowedTools(environment: command.env),
                              commandShell: shell, path: try #require(turn["PATH"]).replacingOccurrences(of: "/person/bin", with: "{{path}}"),
                              tools: tools.map { Tool(name: $0.name, description: $0.description, parameters: $0.parameters) }.sorted { $0.name < $1.name })
        let data = try encoder.encode(surface) + Data([10])
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("evals/surface.json")
        if ValidationGolden.regenerating { try data.write(to: file) }
        #expect(try Data(contentsOf: file) == data, "run scripts/regenerate_golden.py eval-surface")
    }
}
