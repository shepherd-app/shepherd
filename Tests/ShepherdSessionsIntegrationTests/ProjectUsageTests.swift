import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// The owner reads a Project's spend from where its threads keep it: each task's pi session file in Shepherd's pi home, and each
/// helper's file beside the extension socket.
@Suite("Project usage", .integrationTimeLimit)
struct ProjectUsageTests {
    typealias Rig = ProjectRuntimeTests.Rig

    private func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func call(model: String, input: Int, output: Int, at ms: Double) throws -> String {
        try line(["type": "message", "id": UUID().uuidString.prefix(8).description, "timestamp": "2027-01-15T08:00:00.000Z",
                  "message": ["role": "assistant", "provider": "anthropic", "model": model, "timestamp": ms, "content": [],
                              "usage": ["input": input, "output": output, "cacheRead": 0, "cacheWrite": 0,
                                        "cost": ["total": 0.25]]]])
    }

    @Test func aTasksThreadAndItsHelpersAreCountedFromTheirSessionFiles() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Audit tests", prompt: "hello"))
        try await eventually("turn stopped") { rig.host.server.state.projects[0].tasks.first?.phase == .settled }
        let task = try #require(rig.host.server.state.projects[0].tasks.first)
        let sessionID = try #require(task.workerSessionID)

        // The worker's file sits in a folder named for some other cwd: a thread moved since.
        let now = Date().timeIntervalSince1970 * 1000
        let folder = rig.host.server.pi.sessionsRoot.appendingPathComponent("--usage-\(UUID().uuidString)--", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let helperID = "native-\(UUID().uuidString)"
        let worker = [#"{"type":"session","version":3,"id":"\#(sessionID)","timestamp":"2027-01-15T08:00:00.000Z","cwd":"/w"}"#,
                      try call(model: "claude-sonnet", input: 1_000, output: 100, at: now - 7_200_000),
                      try line(["type": "custom", "customType": "shepherd-child", "id": "c1", "timestamp": "2027-01-15T08:00:00.000Z",
                                "data": ["id": helperID, "name": "scout", "role": "scout"]]),
                      try call(model: "claude-sonnet", input: 2_000, output: 200, at: now - 60_000)]
        try (worker.joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("2027-01-15T08-00-00-000Z_\(sessionID).jsonl"),
                                                          atomically: true, encoding: .utf8)
        let helperFolder = URL(fileURLWithPath: rig.host.socketPath).deletingLastPathComponent()
            .appendingPathComponent("children/\(helperID)", isDirectory: true)
        try FileManager.default.createDirectory(at: helperFolder, withIntermediateDirectories: true)
        try (try call(model: "claude-haiku", input: 50_000, output: 500, at: now - 30_000) + "\n")
            .write(to: helperFolder.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)

        let read = try await rig.perform(project.id, .usage)
        let usage = try #require(read.usage)
        let row = try #require(usage.threads.first { $0.taskID == task.id })
        #expect(row.title == "Audit tests" && row.role == .task && !row.unavailable)
        #expect(row.helpers.map(\.name) == ["scout"] && row.helpers.first?.tokens.total == 50_500)
        #expect(row.tokens.total == 1_100 + 2_200 + 50_500)
        #expect(row.lastHour.total == 2_200 + 50_500)
        #expect(row.models.map(\.model) == ["anthropic/claude-haiku", "anthropic/claude-sonnet"])
        #expect(usage.tokens.total == row.tokens.total && abs(usage.tokens.cost - 0.75) < 0.0001)
        #expect(rig.host.server.state.projects[0].usage == nil, "usage is a read, never stored with the Project")

        // `project_usage` is the coordinator's; a worker's call is refused.
        let sent = try await rig.perform(project.id, .message(operationID: UUID(), text: "how much have we spent?"))
        let coordinator = try #require(sent.coordinatorAgentID)
        try await eventually("coordinator running") { rig.host.server.state.agents.contains { $0.id == coordinator } }
        let tool = try await rig.host.server.projectTool(agentID: coordinator, projectID: project.id, expectedRevision: 0, request: .usage)
        #expect(tool.usage?.threads.first { $0.taskID == task.id }?.tokens.total == row.tokens.total)
        #expect(tool.usage?.threads.contains { $0.role == .coordinator } == true)
        do {
            _ = try await rig.host.server.projectTool(agentID: task.workerAgentID, projectID: project.id, expectedRevision: 0, request: .usage)
            Issue.record("A worker read the Project's usage")
        } catch let error as LogicalProjectsError { #expect(error.code == "project_scope") }
    }

    /// A second read finds the first one's files cached: work appended since costs only its own bytes,
    /// and a file rewritten outright is counted as rewritten, not appended to.
    @Test func appendedWorkIsReadIncrementallyAndARewriteWholesale() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let project = try await rig.create(), space = try #require(project.linkedSpaces.first?.spaceID)
        _ = try await rig.perform(project.id, .assign(operationID: UUID(), spaceID: space, title: "Audit tests", prompt: "hello"))
        try await eventually("turn stopped") { rig.host.server.state.projects[0].tasks.first?.phase == .settled }
        let task = try #require(rig.host.server.state.projects[0].tasks.first)
        let sessionID = try #require(task.workerSessionID)
        let now = Date().timeIntervalSince1970 * 1000
        let folder = rig.host.server.pi.sessionsRoot.appendingPathComponent("--usage-\(UUID().uuidString)--", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("2027-01-15T08-00-00-000Z_\(sessionID).jsonl")
        let filler = Array(repeating: "filler line of an ordinary session entry, not spend", count: 200)
        try (([try call(model: "claude-sonnet", input: 1_000, output: 100, at: now - 60_000)] + filler).joined(separator: "\n") + "\n")
            .write(to: file, atomically: true, encoding: .utf8)

        func spent() async throws -> Int {
            let read = try await rig.perform(project.id, .usage)
            return try #require(read.usage?.threads.first { $0.taskID == task.id }).tokens.total
        }
        #expect(try await spent() == 1_100)
        let before = rig.host.server.projectUsageCache.bytesRead
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((try call(model: "claude-sonnet", input: 2_000, output: 100, at: now - 30_000) + "\n").utf8))
        try handle.close()
        #expect(try await spent() == 3_200)
        let size = try Data(contentsOf: file).count
        #expect(rig.host.server.projectUsageCache.bytesRead - before < size / 2, "the append re-read the file")

        try ((try call(model: "claude-sonnet", input: 5_000, output: 100, at: now - 10_000)) + "\n")
            .write(to: file, atomically: true, encoding: .utf8)
        #expect(try await spent() == 5_100)
    }
}
