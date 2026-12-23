import Foundation
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

/// Shepherd's tools, approvals and questions through the adapter's own loop: `stub-codex.py` starts the MCP command it
/// is given and calls a host tool through the adapter's private socket.
@Suite("A Codex thread's tools and questions", .integrationTimeLimit)
struct CodexToolConversationTests {
    private final class Adapter: @unchecked Sendable {
        private let input = Pipe(), output = Pipe()
        private let frames = Locked<[Data]>([])
        private let partial = Locked(Data())
        let outcome = Locked<Result<Void, any Error>?>(nil)

        /// `tools` stands in for the signed `--tools-mcp` helper.
        init(_ codex: StubCodex, directory: URL, access: String = "full", tools: URL, extra: [String: String] = [:]) {
            var environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": directory.path]
            environment["SHEPHERD_CODEX_BINARY"] = codex.binary.path
            environment["SHEPHERD_CODEX_HOME"] = codex.home.path
            environment["SHEPHERD_CODEX_SESSION"] = "thread"
            environment["SHEPHERD_CODEX_ACCESS"] = access
            environment[KestrelLaunch.hostToolsKey] = "1"
            environment.merge(extra) { $1 }
            output.fileHandleForReading.readabilityHandler = { [frames, partial] handle in
                let data = handle.availableData
                partial.withValue { buffer in
                    buffer.append(data)
                    while let end = buffer.firstIndex(of: 10) {
                        let line = Data(buffer[buffer.startIndex..<end])
                        buffer.removeSubrange(buffer.startIndex...end)
                        frames.withValue { $0.append(line) }
                    }
                }
            }
            let read = input.fileHandleForReading, write = output.fileHandleForWriting, outcome = outcome
            let env = environment, cwd = directory.path
            Thread {
                let result = Result {
                    try CodexAdapter.run(environment: env, cwd: cwd, input: read, output: write, verify: { _ in },
                                         makeChannel: { try MuseToolChannel(executable: tools, trusts: { _ in true }) })
                }
                outcome.withValue { $0 = result }
            }.start()
        }

        var received: [[String: Any]] {
            frames.current.compactMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        }

        func events(_ type: String) -> [[String: Any]] { received.filter { $0["type"] as? String == type } }

        func send(_ frame: [String: Any]) throws {
            try AdapterLines.write(frame, to: input.fileHandleForWriting)
        }

        func register() throws {
            try send(["type": "register_tools", "id": "r", "tools": [
                ["name": "notify", "description": "Tell the person", "parameters": ["type": "object"]] as [String: Any],
            ]])
        }

        func close() async throws {
            try input.fileHandleForWriting.close()
            try await eventually("the adapter ends") { outcome.current != nil }
            output.fileHandleForReading.readabilityHandler = nil
        }
    }

    private func scratch() throws -> (StubCodex, URL) {
        let directory = try makeScratchDirectory("codex-tools")
        let codex = try StubCodex.install(in: directory)
        return (codex, codex.folder)
    }

    @Test func aHostToolIsListedBeforeTheThreadOpensAndAnswersThroughTheSocket() async throws {
        let (codex, directory) = try scratch()
        let adapter = Adapter(codex, directory: directory, tools: try codex.toolRelay(),
                              extra: ["SHEPHERD_CODEX_MCP": #"{"broken":{"command":"/nonexistent","required":false}}"#])
        try adapter.send(["type": "prompt", "id": "p", "message": "tool"])
        try adapter.register()
        try await eventually("the call") { !adapter.events("tool_request").isEmpty }
        let call = try #require(adapter.events("tool_request").first)
        #expect(call["toolName"] as? String == "notify")
        try adapter.send(["type": "tool_response", "id": call["id"] ?? "", "content": [["type": "text", "text": "told"]]])
        try await eventually("settled") { !adapter.events("agent_settled").isEmpty }
        let end = try #require(adapter.events("tool_execution_end").first)
        #expect(end["toolName"] as? String == "notify")
        #expect(end["isError"] as? Bool == false)
        let notices = adapter.events("message_end").compactMap { ($0["message"] as? [String: Any])?["content"] as? String }
        #expect(notices.filter { $0.contains("broken") }.count == 1)
        try await adapter.close()
        #expect(codex.refused == nil)
    }

    @Test func anApprovalInARestrictedThreadWaitsForThePersonAndStopTakesItBack() async throws {
        let (codex, directory) = try scratch()
        let adapter = Adapter(codex, directory: directory, access: "restricted", tools: try codex.toolRelay())
        try adapter.register()
        try adapter.send(["type": "prompt", "id": "p", "message": "approve"])
        try await eventually("the card") { !adapter.events("extension_ui_request").isEmpty }
        let card = try #require(adapter.events("extension_ui_request").first?["id"] as? String)
        try adapter.send(["type": "extension_ui_response", "id": card, "value": "Allow once"])
        try await eventually("settled") { !adapter.events("agent_settled").isEmpty }
        try adapter.send(["type": "prompt", "id": "q", "message": "approve"])
        try await eventually("the next card") { adapter.events("extension_ui_request").count == 2 }
        try adapter.send(["type": "abort", "id": "stop"])
        try await eventually("stopped") { adapter.events("agent_settled").count == 2 }
        #expect(adapter.events("extension_ui_withdraw").count == 1)
        try await adapter.close()
    }

    @Test func toolsThatCannotStartStopTheThread() async throws {
        let (codex, directory) = try scratch()
        let adapter = Adapter(codex, directory: directory, tools: directory.appendingPathComponent("missing"))
        try adapter.register()
        try await eventually("the adapter ends") { adapter.outcome.current != nil }
        #expect(throws: CodexFailure.self) { try adapter.outcome.current?.get() }
        #expect(codex.requests("turn/start").isEmpty)
        try await adapter.close()
    }
}
