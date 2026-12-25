import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestKit
import ShepherdTestSupport

/// The host runs a Codex thread's Notification hooks from the events its adapter emits (`MuseHookTests`).
@Suite("Codex notification hooks", .integrationTimeLimit)
struct CodexHookTests {
    @Test func failuresSignInsAndCodexsOwnQuestionsNotify() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-hooks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = folder.appendingPathComponent("space")
        try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        let hooks: [String: Any] = ["hooks": ["Notification": [["hooks": [["type": "command", "command": "cat >> heard; echo >> heard"]]]]]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: space.appendingPathComponent(".shepherd/hooks.json"))

        let queue = DispatchQueue(label: "codex-hooks")
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
            "SHEPHERD_HARNESS_ENGINE": "codex", HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
        ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
        defer { withExtendedLifetime(features) {} }
        #expect(features.adapterAsks && features.holds == [.input, .settle, .tool] && features.harnessName == "Codex")
        func failed(_ message: String) -> RPCEvent {
            .agentEnd(messages: [RPCMessage(role: "assistant", content: [], stopReason: "error", errorMessage: message)], willRetry: false)
        }
        queue.sync {
            features.observe(failed(CodexProblem.other.message))
            features.observe(failed(CodexProblem.signedOut.message))
            features.observe(.extensionUIRequest(RPCExtensionUIRequest(id: "a", method: "select", title: "Codex: bash")))
        }
        try await eventually("all three notifications") {
            let heard = (try? String(contentsOf: space.appendingPathComponent("heard"), encoding: .utf8)) ?? ""
            return ["failed", "signed_out", "question"].allSatisfy { heard.contains("\"\($0)\"") }
        }
    }

    /// Codex's own hooks files name its patch tool `apply_patch`; the host is told of one as `write` or `edit`.
    @Test(arguments: [("codex", "apply_patch", "edit", false), ("codex", "apply_patch", "write", false),
                      ("codex", "apply_patch", "bash", true), ("claude", "apply_patch", "edit", true),
                      ("codex", "Edit|Write", "edit", false)])
    func aHookOnApplyPatchSeesCodexsPatches(_ harness: String, _ matcher: String, _ tool: String, _ allowed: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-hooks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = folder.appendingPathComponent("space")
        try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        let hooks: [String: Any] = ["hooks": ["PreToolUse": [["matcher": matcher, "hooks": [["type": "command", "command": "echo no >&2; exit 2"]]]]]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: space.appendingPathComponent(".shepherd/hooks.json"))

        let queue = DispatchQueue(label: "codex-hooks-patch")
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
            "SHEPHERD_HARNESS_ENGINE": harness, HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
        ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
        defer { withExtendedLifetime(features) {} }
        let answered = Locked<Bool?>(nil)
        queue.sync {
            features.hooks?.beforeTool(name: tool, callID: "call", arguments: .object(["path": .string("a.txt")])) { verdict in
                answered.withValue { $0 = verdict.allowed }
            }
        }
        try await eventually("the hooks' verdict") { answered.current != nil }
        #expect(answered.current == allowed)
    }

    /// A thread can go while its hook still runs, on another queue than the one the hook's answer comes back on.
    @Test func aHookThatOutlivesItsThreadSaysNothing() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("codex-hooks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = folder.appendingPathComponent("space")
        try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        let hooks: [String: Any] = ["hooks": ["Notification": [["hooks": [["type": "command", "command": "echo >> ran", "statusMessage": "Telling you"]]]]]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: space.appendingPathComponent(".shepherd/hooks.json"))

        let queue = DispatchQueue(label: "codex-hooks-gone")
        var features: KestrelFeatures? = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
            "SHEPHERD_HARNESS_ENGINE": "codex", HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
        ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
        // What an answer under way on the queue holds as the last owner of the features lets go.
        let running = try #require(features?.hooks)
        defer { withExtendedLifetime(running) {} }
        let answered = Locked(false)
        let ended = Locked(false)
        Self.fire(running, on: queue, answered: answered, ended: ended)
        weak var gone = features
        features = nil
        let released = gone == nil
        queue.resume()
        #expect(released)
        try await eventually("the hook to finish") { ended.current }
        #expect(FileManager.default.fileExists(atPath: space.appendingPathComponent("ran").path))
        #expect(!answered.current)
    }

    /// Fires the hook and leaves the queue suspended, so its status and its answer both come once the features are gone.
    /// Its own function: an async one keeps its locals, the marker among them, until it returns.
    private static func fire(_ hooks: KestrelHooks, on queue: DispatchQueue, answered: Locked<Bool>, ended: Locked<Bool>) {
        let held = Waiting(ended)
        queue.sync {
            hooks.fire(.notification, [:]) { _ in withExtendedLifetime(held) { answered.withValue { $0 = true } } }
            queue.suspend()
        }
    }

    /// Kept by a hook's completion until the answer has been given or dropped.
    private final class Waiting {
        let ended: Locked<Bool>
        init(_ ended: Locked<Bool>) { self.ended = ended }
        deinit { ended.withValue { $0 = true } }
    }

    /// Claude Code's adapter only tells of a compaction, and the host runs both hooks and then the thread's start.
    @Test func claudesCompactionRunsItsHooks() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("claude-hooks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = folder.appendingPathComponent("space")
        try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        func command(_ line: String) -> [[String: Any]] { [["hooks": [["type": "command", "command": line]]]] }
        let hooks: [String: Any] = ["hooks": ["PreCompact": command("touch before"), "PostCompact": command("touch after"),
                                              "SessionStart": command("cat >> started")]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: space.appendingPathComponent(".shepherd/hooks.json"))

        let queue = DispatchQueue(label: "claude-hooks")
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
            "SHEPHERD_HARNESS_ENGINE": "claude", HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
        ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
        defer { withExtendedLifetime(features) {} }
        queue.sync {
            for phase in ["start", "end"] {
                features.handle(kind: "compaction_hook", id: phase, fields: .object(["phase": .string(phase), "trigger": .string("auto")]))
            }
        }
        try await eventually("both compaction hooks and the start after it") {
            let heard = (try? String(contentsOf: space.appendingPathComponent("started"), encoding: .utf8)) ?? ""
            return heard.contains("compact") && ["before", "after"].allSatisfy {
                FileManager.default.fileExists(atPath: space.appendingPathComponent($0).path)
            }
        }
    }
}
