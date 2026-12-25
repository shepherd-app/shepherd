import Foundation
import Testing
@testable import ShepherdSessions

@Suite("Claude restart recovery helpers")
struct ClaudeRestartRecoveryTests {
    @Test func continuationPromptNamesInterruptedCommandsAndWarnsAgainstBlindRepeat() {
        let tools = [
            ClaudeAdapter.ActiveTool(id: "t1", name: "bash", summary: "npm run migrate"),
            ClaudeAdapter.ActiveTool(id: "t2", name: "edit", summary: "/tmp/app.swift")
        ]
        let prompt = ClaudeAdapter.continuationPrompt(interruptedTools: tools)
        #expect(prompt.contains("bash: npm run migrate"))
        #expect(prompt.contains("edit: /tmp/app.swift"))
        #expect(prompt.contains("Do not blindly repeat a half-finished command"))
    }

    @Test func continuationPromptWithoutToolsStillWarnsBeforeSideEffects() {
        let prompt = ClaudeAdapter.continuationPrompt(interruptedTools: [])
        #expect(prompt.contains("verify what already happened"))
        #expect(prompt.contains("blindly repeat"))
    }

    @Test func recoveryFenceIsDeterministicAndSensitiveToInputs() {
        let a = ClaudeAdapter.recoveryFence(session: "s1", nativeID: "11111111-1111-1111-1111-111111111111", lines: 4)
        let b = ClaudeAdapter.recoveryFence(session: "s1", nativeID: "11111111-1111-1111-1111-111111111111", lines: 4)
        let c = ClaudeAdapter.recoveryFence(session: "s1", nativeID: "11111111-1111-1111-1111-111111111111", lines: 5)
        let d = ClaudeAdapter.recoveryFence(session: "s2", nativeID: "11111111-1111-1111-1111-111111111111", lines: 4)
        #expect(a == b)
        #expect(a != c)
        #expect(a != d)
        #expect(a.count == 64)
    }

    @Test func toolSummaryExtractsBashAndFilePathsAndClipsLongCommands() {
        #expect(ClaudeAdapter.toolSummary("bash", args: ["command": "  swift test  "]) == "swift test")
        #expect(ClaudeAdapter.toolSummary("edit", args: ["path": "/repo/file.swift"]) == "/repo/file.swift")
        #expect(ClaudeAdapter.toolSummary("read", args: ["file_path": "/repo/other.swift"]) == "/repo/other.swift")
        #expect(ClaudeAdapter.toolSummary("read", args: [:]) == nil)
        let long = String(repeating: "x", count: 250)
        let clipped = ClaudeAdapter.toolSummary("bash", args: ["command": long])
        #expect(clipped?.count == 201)
        #expect(clipped?.hasSuffix("…") == true)
    }
}
