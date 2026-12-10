import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// The pushed-state frame a summaries client reads: bounded by what its lists draw, however large the
/// full records behind it are. Byte counts, never timings.
@Suite("Project summary frames")
struct ProjectSummaryFrameTests {
    private func project(_ index: Int, messagesBytes: Int) -> Project {
        var project = Project(name: "Project \(index)", goal: "goal \(index)")
        project.tasks = [.init(operationID: UUID(), spaceID: SpaceID(), title: "Task \(index)", prompt: "prompt",
                               phase: .settled, revision: 2)]
        project.tasks[0].workerSessionID = "session-\(index)"
        project.tasks[0].outcomes = [.init(id: UUID(), operationID: project.tasks[0].operationID, kind: .accepted,
                                           evidence: "PR #1", recordedAt: 1)]
        project.messages = [.init(id: UUID(), text: String(repeating: "m", count: messagesBytes), phase: .delivered)]
        project.memory = [.init(text: "a remembered fact", source: "Task task-0", createdAt: 1)]
        project.decisions = [
            .init(id: UUID(), question: "Ship?", options: [.init(label: "Yes"), .init(label: "No")], phase: .open, revision: 1),
            .init(id: UUID(), question: "Old?", options: [.init(label: "Yes"), .init(label: "No")], phase: .closed, revision: 2),
        ]
        return project
    }

    private func frameBytes(_ state: ShepherdState) throws -> Int {
        try NDJSON.encode(RemoteReply.stateChanged(state: state)).count
    }

    @Test func aLargeProjectSetStaysUnderTheRemoteFrameCeilingAsSummaries() throws {
        // 32 Projects (the maximum) with ~35 KB of conversation each: the full workspace frame is over
        // the 1 MiB remote cap, the summary frame is not.
        let state = ShepherdState(projects: (0..<32).map { project($0, messagesBytes: 35_000) })
        let full = try frameBytes(state)
        let summarized = try frameBytes(state.withProjectSummaries)
        #expect(full > NDJSON.maxPayloadBytes, "full frame \(full) B")
        #expect(summarized <= NDJSON.maxPayloadBytes, "summary frame \(summarized) B")
        #expect(summarized < full / 4)
    }

    @Test func summariesRoundTripAndStandInForTheFullRecordInLists() throws {
        var project = project(0, messagesBytes: 500)
        project.tasks[0].question = "Deploy where?"
        project.tasks[0].phase = .waiting
        project.tasks[0].pendingAnswer = .init(operationID: UUID(), sessionID: "s", generation: "g", dialogID: "d",
                                                request: Data(repeating: 7, count: 400), phase: .queued)
        let state = ShepherdState(projects: [project])
        let summarized = state.withProjectSummaries
        #expect(summarized.projects.isEmpty)
        #expect(summarized.projectSummaries?.count == 1)
        let decoded = try NDJSON.decode(ShepherdState.self, from: NDJSON.encode(summarized).dropLast())
        #expect(decoded == summarized)

        let stub = try #require(summarized.projectSummaries).first.map(Project.init(summary:))
        #expect(stub?.id == project.id && stub?.name == project.name && stub?.revision == project.revision)
        #expect(stub?.tasks.first?.title == "Task 0" && stub?.tasks.first?.phase == .waiting)
        #expect(stub?.tasks.first?.question == "Deploy where?")
        #expect(stub?.tasks.first?.pendingAnswer?.phase == .queued)
        #expect(stub?.tasks.first?.pendingAnswer?.request.isEmpty == true, "the envelope never travels")
        #expect(stub?.tasks.first?.prompt.isEmpty == true)
        #expect(stub?.messages.isEmpty == true && stub?.memory.isEmpty == true)
        #expect(stub?.decisions.map(\.phase) == [.open], "settled decisions ride only the full record")
        #expect(stub?.tasks.first?.currentOutcome?.kind == .accepted)

        #expect(summarized.persisted.projectSummaries == nil, "summaries are a wire view, never saved")
    }
}
