import Foundation
import ShepherdTestKit
import ShepherdTestSupport
import Testing
@testable import ShepherdSessions

/// The Codex adapter's own loop over real pipes, against `stub-codex.py`.
@Suite("A Codex thread's conversation", .integrationTimeLimit)
struct CodexConversationTests {
    /// One adapter on its own thread, spoken to as the host speaks.
    private final class Adapter: @unchecked Sendable {
        private let input = Pipe(), output = Pipe()
        private let frames = Locked<[Data]>([])
        private let partial = Locked(Data())
        let outcome = Locked<Result<Void, any Error>?>(nil)

        init(_ codex: StubCodex, directory: URL) {
            var environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin", "HOME": directory.path,
                               "OPENAI_API_KEY": "must-not-pass"]
            environment["SHEPHERD_CODEX_BINARY"] = codex.binary.path
            environment["SHEPHERD_CODEX_HOME"] = codex.home.path
            environment["SHEPHERD_CODEX_SESSION"] = "thread"
            environment["SHEPHERD_CODEX_ACCESS"] = "full"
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
                    try CodexAdapter.run(environment: env, cwd: cwd, input: read, output: write, verify: { _ in })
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

        func close() async throws {
            try input.fileHandleForWriting.close()
            try await eventually("the adapter ends") { outcome.current != nil }
            output.fileHandleForReading.readabilityHandler = nil
        }
    }

    private func scratch() throws -> (StubCodex, URL) {
        let directory = try makeScratchDirectory("codex-thread")
        let codex = try StubCodex.install(in: directory)
        return (codex, codex.folder)
    }

    private func gone(_ codex: StubCodex) async throws {
        try await eventually("no codex left") { codex.processIDs.allSatisfy { kill($0, 0) != 0 } }
    }

    /// The command the stub's turn started, once it runs.
    private func command(_ codex: StubCodex, _ adapter: Adapter) async throws -> pid_t {
        try await eventually("the command") { !adapter.events("tool_execution_start").isEmpty }
        let command = try #require(codex.commandIDs.first)
        #expect(kill(command, 0) == 0)
        return command
    }

    private func steering(_ adapter: Adapter) -> [[String]] {
        adapter.events("queue_update").map { $0["steering"] as? [String] ?? [] }
    }

    @Test func aTurnStreamsAndTheNextAdapterResumesIt() async throws {
        let (codex, directory) = try scratch()
        let first = Adapter(codex, directory: directory)
        try first.send(["type": "prompt", "id": "p", "message": "hello"])
        try await eventually("settled") { !first.events("agent_settled").isEmpty }
        #expect(!first.events("message_update").isEmpty)
        try await first.close()

        let second = Adapter(codex, directory: directory)
        try second.send(["type": "get_messages", "id": "m"])
        try await eventually("history") { !second.events("response").isEmpty }
        let data = second.events("response").first?["data"] as? [String: Any]
        #expect((data?["messages"] as? [[String: Any]])?.compactMap { $0["role"] as? String } == ["user", "assistant"])
        try await second.close()
        #expect(codex.requests("thread/start").count == 1)
        #expect(codex.requests("thread/resume").count == 1)
        #expect(codex.refused == nil)
        try await gone(codex)
    }

    @Test func stopEndsAHangingTurn() async throws {
        let (codex, directory) = try scratch()
        let adapter = Adapter(codex, directory: directory)
        try adapter.send(["type": "prompt", "id": "p", "message": "hang"])
        try await eventually("streaming") { !adapter.events("message_update").isEmpty }
        try adapter.send(["type": "abort", "id": "stop"])
        try await eventually("settled") { !adapter.events("agent_settled").isEmpty }
        try await adapter.close()
        try await gone(codex)
    }

    /// Codex leaves an interrupted turn's command running, and answers for a steer it then never reads.
    @Test func stopEndsTheTurnsCommandAndHandsBackItsUnreadSteer() async throws {
        let (codex, directory) = try scratch()
        let adapter = Adapter(codex, directory: directory)
        try adapter.send(["type": "prompt", "id": "p", "message": "hold"])
        let command = try await command(codex, adapter)
        try adapter.send(["type": "prompt", "id": "s", "message": "unread nudge", "streamingBehavior": "steer"])
        try await eventually("the steer taken") { adapter.events("response").contains { $0["id"] as? String == "s" } }
        #expect(steering(adapter) == [["unread nudge"]])
        try adapter.send(["type": "clear_queue", "id": "early"])
        try adapter.send(["type": "abort", "id": "stop"])
        try await eventually("settled") { !adapter.events("agent_settled").isEmpty }
        try adapter.send(["type": "clear_queue", "id": "late"])
        try adapter.send(["type": "clear_queue", "id": "again"])
        try await eventually("the answers") { adapter.events("response").contains { $0["id"] as? String == "again" } }
        let returned = ["early", "late", "again"].map { id in
            (adapter.events("response").first { $0["id"] as? String == id }?["data"] as? [String: Any])?["steering"] as? [String]
        }
        #expect(returned == [[], ["unread nudge"], []])
        #expect(steering(adapter) == [["unread nudge"], []])
        // The adapter and its codex still run: ending them is not what ended the command.
        try await eventually("the command to end") { kill(command, 0) != 0 }
        #expect(adapter.outcome.current == nil)
        #expect(codex.requests("thread/backgroundTerminals/terminate").count == 1)
        try await adapter.close()
        try await gone(codex)
    }

    @Test func aCrashMidTurnClosesItsRowsAndEndsTheAdapterAndItsCommand() async throws {
        let (codex, directory) = try scratch()
        let adapter = Adapter(codex, directory: directory)
        try adapter.send(["type": "prompt", "id": "p", "message": "crash"])
        let command = try await command(codex, adapter)
        try adapter.send(["type": "prompt", "id": "s", "message": "unread nudge", "streamingBehavior": "steer"])
        try await eventually("the adapter ends") { adapter.outcome.current != nil && !adapter.events("agent_settled").isEmpty }
        #expect(adapter.events("tool_execution_end").first?["isError"] as? Bool == true)
        #expect(steering(adapter) == [["unread nudge"]], "the host still holds what Codex never read")
        #expect(throws: CodexFailure.self) { try adapter.outcome.current?.get() }
        try await eventually("the command to end") { kill(command, 0) != 0 }
        try await adapter.close()
        try await gone(codex)
    }

    /// Codex answered for the message and was gone before it recorded it.
    @Test func aMessageACrashLostIsDeliveredOnceByTheNextAdapter() async throws {
        let (codex, directory) = try scratch()
        let first = Adapter(codex, directory: directory)
        try first.send(["type": "prompt", "id": "p", "message": "lost words"])
        try await eventually("the adapter ends") { first.outcome.current != nil && !first.events("agent_settled").isEmpty }
        try await first.close()

        let second = Adapter(codex, directory: directory)
        for (index, text) in ["again", "more"].enumerated() {
            try second.send(["type": "prompt", "id": text, "message": text])
            try await eventually("the reply to \(text)") { second.events("agent_settled").count == index + 1 }
        }
        try await second.close()
        #expect(codex.requests("thread/resume").count == 1)
        let inputs = codex.requests("turn/start").map { params in
            (params["input"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
        }
        #expect(inputs.map { $0.filter { $0.contains("lost words") }.count } == [1, 1, 0])
        #expect(inputs.map(\.last) == ["lost words", "again", "more"])
        try await gone(codex)
    }

    /// A thread that is closed takes its running command with it.
    @Test func closingTheAdapterEndsARunningCommand() async throws {
        let (codex, directory) = try scratch()
        let adapter = Adapter(codex, directory: directory)
        try adapter.send(["type": "prompt", "id": "p", "message": "hold"])
        let command = try await command(codex, adapter)
        try await adapter.close()
        try await eventually("the command to end") { kill(command, 0) != 0 }
        try await gone(codex)
    }
}
