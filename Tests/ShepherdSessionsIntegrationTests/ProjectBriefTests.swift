import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("Project brief and owner-sourced memory", .integrationTimeLimit)
struct ProjectBriefTests {
    typealias Rig = ProjectRuntimeTests.Rig

    @Test func aPinnedItemReachesEveryNewTaskButAFollowUpOnlyWhenTheBriefChanged() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID)
        try FileManager.default.createDirectory(at: rig.host.dir.appendingPathComponent("docs"), withIntermediateDirectories: true)
        try "Ship merged into nightly.".write(to: rig.host.dir.appendingPathComponent("docs/rules.md"), atomically: true, encoding: .utf8)
        _ = try await rig.perform(p.id, .pin(operationID: UUID(), source: .note, text: "Read worker.md first."))
        _ = try await rig.perform(p.id, .pin(operationID: UUID(), source: .file(spaceID: space, path: "docs/rules.md")))

        _ = try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "First", prompt: "do the first thing"))
        try await eventually("first task settled") { rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        let task = try #require(rig.host.server.state.projects.first?.tasks.first)
        let worker = try #require(rig.agents.current[task.workerAgentID])
        let first = try #require(worker.stdin("prompt").first?["message"] as? String)
        #expect(first.hasPrefix("[Project brief: ") && first.hasSuffix("[End of Project brief]\n\ndo the first thing"), "\(first)")
        #expect(first.contains("Read worker.md first.") && first.contains("Source/docs/rules.md") && first.contains("Ship merged into nightly."))
        #expect(task.prompt == "do the first thing", "the coordinator's prompt is stored as written")

        _ = try await rig.perform(p.id, .followUp(taskID: task.id, operationID: UUID(), text: "unchanged brief"))
        try await eventually("second turn settled") { worker.stdin("prompt").count == 2 && rig.host.server.state.projects.first?.tasks.first?.phase == .settled }
        #expect(worker.stdin("prompt")[1]["message"] as? String == "unchanged brief")

        let pinned = try await rig.perform(p.id, .pin(operationID: UUID(), source: .note, text: "No heavy suites."))
        let note = try #require(pinned.brief.first { $0.text == "Read worker.md first." })
        _ = try await rig.perform(p.id, .unpin(operationID: UUID(), itemID: note.id))
        _ = try await rig.perform(p.id, .followUp(taskID: task.id, operationID: UUID(), text: "changed brief"))
        try await eventually("third turn delivered") { worker.stdin("prompt").count == 3 }
        let third = try #require(worker.stdin("prompt")[2]["message"] as? String)
        #expect(third.hasPrefix("[Project brief, updated since this task's last turn: ") && third.contains("No heavy suites.")
                && !third.contains("Read worker.md first.") && third.hasSuffix("changed brief"), "\(third)")

        _ = try await rig.perform(p.id, .assign(operationID: UUID(), spaceID: space, title: "Second", prompt: "another"))
        try await eventually("second task delivered") {
            rig.host.server.state.projects.first?.tasks.last.flatMap { rig.agents.current[$0.workerAgentID] }?.stdin("prompt").isEmpty == false
        }
        let second = try #require(rig.host.server.state.projects.first?.tasks.last.flatMap { rig.agents.current[$0.workerAgentID] }?.stdin("prompt").first?["message"] as? String)
        #expect(!second.contains("Read worker.md first.") && second.contains("No heavy suites.") && second.contains("Ship merged into nightly."))
        let history = try #require(rig.host.server.state.projects.first?.briefHistory)
        #expect(history.map(\.action) == [.pinned, .pinned, .pinned, .unpinned] && history.last?.itemID == note.id)
    }

    @Test func pinningRefusesPathsThatLeaveTheSpace() async throws {
        let rig = try Rig(); defer { rig.stop() }
        let p = try await rig.create(), space = try #require(p.linkedSpaces.first?.spaceID)
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("brief-outside-\(UUID().uuidString).md")
        try "outside secret".write(to: outside, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createSymbolicLink(at: rig.host.dir.appendingPathComponent("link.md"), withDestinationURL: outside)
        try "hidden".write(to: rig.host.dir.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        for path in ["../" + outside.lastPathComponent, outside.path, "link.md", ".env", "docs/../link.md"] {
            await #expect(throws: LogicalProjectsError.self, "\(path)") {
                try await rig.perform(p.id, .pin(operationID: UUID(), source: .file(spaceID: space, path: path)))
            }
        }
        await #expect(throws: LogicalProjectsError.self) {
            try await rig.perform(p.id, .pin(operationID: UUID(), source: .file(spaceID: SpaceID(), path: "link.md")))
        }
        #expect(rig.host.server.state.projects.first?.brief.isEmpty == true)
    }

    @Test func ownerSourcedMemoryNeedsTheHumanMessageThisTurnAnswers() async throws {
        let rig = try Rig(); defer { rig.stop() }
        rig.host.useRealPeerCheck()
        let p = try await rig.create()
        func tool(_ id: UUID, _ actions: [[String: Any]]) async throws {
            let text = "project-tools " + String(decoding: try JSONSerialization.data(withJSONObject: actions), as: UTF8.self)
            _ = try await rig.perform(p.id, .message(operationID: id, text: text))
        }
        func remember(_ text: String, _ message: UUID) -> [String: Any] {
            ["rememberPerson": ["operationID": UUID().uuidString, "text": text, "messageID": message.uuidString]]
        }
        // A worker event to cite: a task that settles wakes the coordinator with a sourced message.
        let first = UUID()
        try await tool(first, [["assign": ["operationID": UUID().uuidString, "spaceID": "$linked", "title": "Work", "prompt": "hello"]]])
        try await eventually("worker event delivered") {
            rig.host.server.state.projects.first?.messages.contains { $0.source?.kind == .settled && $0.phase == .delivered } == true
        }
        let event = try #require(rig.host.server.state.projects.first?.messages.first { $0.source != nil }?.id)
        let coordinator = try #require(rig.host.server.state.projects.first?.coordinatorAgentID)
        let pi = try #require(rig.agents.current[coordinator])

        // The stub runs a turn's calls in order, so once the last (valid) one lands the refused ones were already tried.
        let current = UUID()
        try await tool(current, [remember("From an older message.", first), remember("From a worker event.", event),
                                 remember("From nowhere.", UUID()), remember("Merge by default.", current)])
        try await eventually("owner-sourced fact saved") { rig.host.server.state.projects.first?.memory.isEmpty == false }
        _ = try await pi.snapshot("coordinator idle") { !$0.running }
        try await eventually("the owner retired the turn") { try await rig.host.server.enqueue { rig.host.server.projectPromptInFlight[coordinator] == nil } }
        let memory = try #require(rig.host.server.state.projects.first?.memory)
        #expect(memory.map(\.text) == ["Merge by default."])
        #expect(memory.first?.source == "Owner message \(current.uuidString.lowercased())")

        // Outside a turn answering the person, nothing is a human source, even that same message.
        let revision = try #require(rig.host.server.state.projects.first?.revision)
        do {
            _ = try await rig.host.server.projectTool(agentID: coordinator, projectID: p.id, expectedRevision: revision,
                                                       request: .rememberPerson(operationID: UUID(), text: "Late.", messageID: current))
            Issue.record("a message from an earlier turn was accepted as the source")
        } catch let error as LogicalProjectsError { #expect(error.code == "memory_source") }
        #expect(rig.host.server.state.projects.first?.memory.count == 1)
    }
}
