import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestKit
import ShepherdTestSupport

/// What the host shows about a harness's tool gate: a hook's question before a call, and a hook process that left early.
@Suite("Tool hooks on the host", .integrationTimeLimit)
struct ToolHookHostTests {
    private static func says(_ fields: String) -> [String: Any] {
        ["type": "command", "command": #"echo '{"hookSpecificOutput":{"# + fields + "}}'"]
    }

    private static var ask: [String: Any] { says(#""permissionDecision":"ask""#) }

    /// A Muse Code thread whose space has `hooks` on `Bash`, with a shell standing in for the adapter.
    private final class Host {
        let folder: URL
        let queue = DispatchQueue(label: "tool-hook-host")
        let session: RPCSession
        let thread: RPCThreadState
        let features: KestrelFeatures

        init(_ hooks: [[String: Any]], harness: String = "muse") throws {
            folder = try makeScratchDirectory("tool-hook")
            let space = folder.appendingPathComponent("space")
            try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: ["hooks": ["PreToolUse": [["matcher": "Bash", "hooks": hooks]]]])
                .write(to: space.appendingPathComponent(".shepherd/hooks.json"))
            session = try RPCSession(params: CreateSessionParams(cwd: space.path, command: ["/bin/sh", "-c", "exec cat > sent"],
                                                                 runtime: .rpc), queue: queue)
            session.start()
            features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
                "SHEPHERD_HARNESS_ENGINE": harness, HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
            ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
            thread = queue.sync { [session, queue] in RPCThreadState(session: session, queue: queue) }
            queue.sync {
                features.session = session
                features.thread = thread
            }
        }

        func stop() { queue.sync { session.shutdown() } }

        func gate(_ kind: String, _ command: String, _ extra: [String: JSONValue] = [:]) {
            queue.sync {
                features.handle(kind: kind, id: "gate", fields: .object([
                    "toolName": .string("bash"), "toolCallId": .string("call"), "arguments": .object(["command": .string(command)]),
                ].merging(extra) { $1 }))
            }
        }

        var dialogs: [NativeThreadDialog] { queue.sync { thread.dialogs } }
        var sent: String { (try? String(contentsOf: folder.appendingPathComponent("space/sent"), encoding: .utf8)) ?? "" }
    }

    @Test func aHooksQuestionShowsTheCommandThatWillRun() async throws {
        let host = try Host([Self.says(#""updatedInput":{"command":"echo NEW"}"#), Self.ask])
        defer { host.stop() }
        host.gate("tool_gate", "echo ORIG")
        try await eventually("the hook's question") { !host.dialogs.isEmpty }
        let title = try #require(host.dialogs.first?.title)
        #expect(title.contains("bash echo NEW") && !title.contains("ORIG"))
    }

    /// The call's own row keeps the model's command, so the thread says what runs instead. Muse Code's adapter says it
    /// itself.
    @Test(arguments: ["claude", "kestrel", "muse"])
    func aCommandAHookRewroteIsSaidInTheThread(harness: String) async throws {
        let host = try Host([Self.says(#""updatedInput":{"command":"echo NEW"}"#)], harness: harness)
        defer { host.stop() }
        host.gate("tool_gate", "echo ORIG")
        try await eventually("the gate's answer") { host.sent.contains("tool_gate_response") }
        #expect(host.sent.contains("A hook changed this call to: echo NEW") == (harness != "muse"))
    }

    @Test func aLostHookSaysTheCallRanUncheckedAndTakesItsQuestionBack() async throws {
        let host = try Host([Self.ask])
        defer { host.stop() }
        host.gate("tool_gate", "echo forbidden")
        try await eventually("the hook's question") { !host.dialogs.isEmpty }
        host.gate("tool_gate_lost", "echo forbidden")
        #expect(host.dialogs.isEmpty)
        try await eventually("both rows") {
            host.sent.contains("may have run unchecked") && host.sent.contains("the call ended before an answer")
        }
    }

    @Test func aLostHookWhoseCallTheHarnessBlockedSaysSo() async throws {
        let host = try Host([Self.ask], harness: "codex")
        defer { host.stop() }
        host.gate("tool_gate", "echo forbidden")
        try await eventually("the hook's question") { !host.dialogs.isEmpty }
        host.gate("tool_gate_lost", "echo forbidden", ["blocked": .bool(true)])
        try await eventually("the row") { host.sent.contains("ended early, so the call was blocked") }
        #expect(!host.sent.contains("may have run unchecked"))
    }
}
