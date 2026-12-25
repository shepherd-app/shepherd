import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

@Suite("Claude Code background command timeout")
struct ClaudeBackgroundTimeoutTests {
    @Test func maxTimeoutIsTwoHours() {
        #expect(ClaudeAdapter.bashMaxTimeoutMs == "7200000")
    }

    @Test func fullAccessInstructionsDescribeTwoHourBackgroundTimeout() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("shepherd-claude-bg-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let harness = ClaudeHarness(support: root)
        var agent = Agent(name: "bg-test", spaceID: SpaceID(), tabID: TabID())
        agent.engine = .claude
        let launch = AgentHarnessLaunch(
            model: "anthropic/sonnet",
            thinking: nil,
            userHome: root.path,
            socketPath: root.appendingPathComponent("host.sock").path,
            instructionsDirectory: root
        )
        let cli = root.appendingPathComponent("claude")
        let command = try harness.command(for: agent, cwd: root.path, launch: launch, executable: cli, environment: [:])
        #expect(command.env["BASH_DEFAULT_TIMEOUT_MS"] == nil)

        let instructionsIndex = try #require(command.argv.firstIndex(of: "--instructions"))
        let instructionsPath = command.argv[instructionsIndex + 1]
        let instructions = try String(contentsOfFile: instructionsPath, encoding: .utf8)
        #expect(instructions.contains("7200000"))
        #expect(instructions.contains("run_in_background"))
    }
}
