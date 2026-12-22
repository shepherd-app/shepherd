import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// The host runs a Muse Code thread's Notification hooks from the events its adapter emits.
@Suite("Muse Code notification hooks", .integrationTimeLimit)
struct MuseHookTests {
    @Test func failuresSignInsAndMusesOwnQuestionsNotify() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("muse-hooks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = folder.appendingPathComponent("space")
        try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        let hooks: [String: Any] = ["hooks": ["Notification": [["hooks": [["type": "command", "command": "cat >> heard; echo >> heard"]]]]]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: space.appendingPathComponent(".shepherd/hooks.json"))

        let queue = DispatchQueue(label: "muse-hooks")
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
            "SHEPHERD_HARNESS_ENGINE": "muse", HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
        ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
        defer { withExtendedLifetime(features) {} }
        func failed(_ message: String) -> RPCEvent {
            .agentEnd(messages: [RPCMessage(role: "assistant", content: [], stopReason: "error", errorMessage: message)], willRetry: false)
        }
        queue.sync {
            features.observe(failed("Muse Code could not finish the turn."))
            features.observe(failed("Sign in to Muse Code in Shepherd, then retry."))
            features.observe(.extensionUIRequest(RPCExtensionUIRequest(id: "a", method: "select", title: "Muse Code: shell")))
        }
        try await eventually("all three notifications") {
            let heard = (try? String(contentsOf: space.appendingPathComponent("heard"), encoding: .utf8)) ?? ""
            return ["failed", "signed_out", "question"].allSatisfy { heard.contains("\"\($0)\"") }
        }
    }

    @Test func whatAHookSaysAtAQuestionWaitsForTheNextPrompt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("muse-hooks-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let space = folder.appendingPathComponent("space")
        try FileManager.default.createDirectory(at: space.appendingPathComponent(".shepherd"), withIntermediateDirectories: true)
        let hooks: [String: Any] = ["hooks": ["Notification": [["hooks": [["type": "command",
            "command": #"echo '{"additionalContext":"look up"}'"#]]]]]]
        try JSONSerialization.data(withJSONObject: hooks).write(to: space.appendingPathComponent(".shepherd/hooks.json"))

        let queue = DispatchQueue(label: "muse-hooks-context")
        // Stands in for the adapter: keeps what the host sends it.
        let session = try RPCSession(params: CreateSessionParams(cwd: space.path, command: ["/bin/sh", "-c", "exec cat > sent"], runtime: .rpc),
                                     queue: queue)
        defer { queue.sync { session.shutdown() } }
        session.start()
        let features = KestrelFeatures(agentID: AgentID(), sessionID: "test", cwd: space.path, environment: [
            "SHEPHERD_HARNESS_ENGINE": "muse", HooksExtension.environmentKey: folder.appendingPathComponent("support/hooks").path,
        ], userHome: folder.appendingPathComponent("home").path, stateDirectory: folder, queue: queue)
        defer { withExtendedLifetime(features) {} }
        queue.sync {
            features.session = session
            features.observe(.extensionUIRequest(RPCExtensionUIRequest(id: "a", method: "select", title: "Muse Code: shell")))
        }
        try await eventually("the hook's context") {
            let sent = (try? String(contentsOf: space.appendingPathComponent("sent"), encoding: .utf8)) ?? ""
            return sent.split(separator: "\n").contains { $0.contains("look up") && $0.contains(#""deliverAs":"context""#) }
        }
    }
}
