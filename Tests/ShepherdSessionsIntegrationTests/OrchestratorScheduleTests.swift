import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Orchestrator scheduler", .integrationTimeLimit)
struct OrchestratorScheduleTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture

    private func revision(_ f: Fixture) throws -> Int { try #require(f.read().leads.first?.revision) }

    @discardableResult
    private func control(_ f: Fixture, _ action: OrchestratorScheduleAction) throws -> OrchestratorResult {
        try f.owner.request(.schedule(f.id, operationID: UUID(), expectedRevision: revision(f), action: action))
    }

    private func pending(_ f: Fixture) throws -> [AssignmentID] {
        try #require(f.read().schedule).filter { $0.position != nil }.map(\.id)
    }

    @Test func failedSignInHasASafeActionableReasonAndCannotBeDispatchedAgain() throws {
        let f = try Fixture()
        let job = try f.assign("Rowan")
        let agent = try #require(f.workers.first?.turn.agent)
        f.owner.finish(agent, result: .failure(OrchestratorTurnFailure.provider("Authentication failed for fixture. private-detail")))
        let page = try f.read()
        let row = try #require(page.schedule?.first { $0.id == job.id })
        #expect(row.position == nil)
        let reason = try #require(row.blockers.first)
        #expect(reason.contains("sign-in") && !reason.contains("private-detail"))
        #expect(page.assignments.first?.detail == reason)
        try control(f, .dispatch)
        #expect(f.workers.count == 1)
    }

    @Test func priorityAndOrderPersistThroughWakeupsAndNeverPreempt() throws {
        let f = try Fixture()
        let first = try f.assign("First"), a = try f.assign("A"), b = try f.assign("B"), c = try f.assign("C")
        let key = UUID()
        let priority = OrchestratorTool.schedule(operationID: key, expectedRevision: try revision(f), action: .priority(assignmentID: b.id, value: 5))
        f.owner.recordActivity(f.lead, kind: .usage, detail: "42 tokens")
        let response = try f.owner.tool(priority, agent: f.lead, spaces: [])
        #expect(try pending(f) == [b.id, a.id, c.id])
        let revised = try revision(f)
        #expect(try f.owner.tool(priority, agent: f.lead, spaces: []) == response)
        #expect(try revision(f) == revised)
        #expect(throws: OrchestrationError.self) {
            try f.owner.tool(.schedule(operationID: key, expectedRevision: revised, action: .dispatch), agent: f.lead, spaces: [])
        }
        for invalid in [[a.id, a.id, b.id], [a.id, b.id], [a.id, b.id, first.id], [a.id, b.id, AssignmentID()]] {
            #expect(throws: OrchestrationError.self) { try control(f, .reorder(assignmentIDs: invalid)) }
        }
        #expect(throws: OrchestrationError.self) { try control(f, .priority(assignmentID: a.id, value: 101)) }
        #expect(throws: OrchestrationError.self) { try control(f, .pause(assignmentID: first.id)) }
        try control(f, .reorder(assignmentIDs: [c.id, b.id, a.id]))
        #expect(throws: OrchestrationError.self) {
            try f.owner.request(.schedule(f.id, operationID: UUID(), expectedRevision: revised, action: .pause(assignmentID: a.id)))
        }
        let dispatch = OrchestratorRequest.schedule(f.id, operationID: UUID(), expectedRevision: try revision(f), action: .dispatch)
        let accepted = try f.owner.request(dispatch)
        #expect(try f.owner.request(dispatch).leads == accepted.leads)
        f.owner.setModels(ScratchServer.standInModels)
        #expect(try pending(f) == [b.id, c.id, a.id])
        #expect(f.workers.map(\.turn.assignment) == [first.id])
        for next in [b.id, c.id, a.id] {
            f.owner.finish(try #require(f.workers.last).turn.agent, result: .success("Done"))
            #expect(f.workers.last?.turn.assignment == next)
        }
    }

    @Test func inspectionReportsEveryGateAndOnlyTheLeadCanChangeScheduling() throws {
        let f = try Fixture()
        let parent = try f.assign("Parent")
        let options = OrchestratorScheduleOptions(priority: 4, paused: true, dependencies: [parent.id])
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: "Second", expertise: "QA", initiative: "Replay", spaceID: f.space.id,
                                     title: "Check", prompt: "Verify", model: "stub/unavailable", schedule: options), agent: f.lead, spaces: [f.space])
        let work = try #require(f.read().assignments.last)
        let worker = try #require(f.workers.first).turn.agent
        let inspected = try f.owner.tool(.inspectSchedule, agent: f.lead, spaces: [])
        let data = Data(try #require(inspected.split(separator: "\n").last).utf8)
        let result = try JSONDecoder().decode(OrchestratorResult.self, from: data)
        let item = try #require(result.schedule?.first)
        #expect(item.id == work.id && item.paused && item.priority == 4 && item.position == 1)
        #expect(item.dependencies == [parent.id])
        #expect(item.blockers.count == 4)
        for text in ["Paused", parent.id.rawValue, "stub/unavailable", "Parent"] {
            #expect(item.blockers.contains { $0.contains(text) })
        }
        let resume = OrchestratorTool.schedule(operationID: UUID(), expectedRevision: try revision(f), action: .resume(assignmentID: work.id))
        #expect(throws: OrchestrationError.self) { try f.owner.tool(.inspectSchedule, agent: worker, spaces: []) }
        #expect(throws: OrchestrationError.self) { try f.owner.tool(resume, agent: worker, spaces: []) }
        _ = try f.owner.tool(resume, agent: f.lead, spaces: [])
        #expect(try f.read().schedule?.first?.blockers.count == 3)
        try control(f, .pause(assignmentID: work.id))
        _ = try f.send("stop Replay")
        #expect(throws: OrchestrationError.self) { try control(f, .resume(assignmentID: work.id)) }
        _ = try f.send("resume Replay")
        #expect(throws: OrchestrationError.self) { try control(f, .resume(assignmentID: work.id)) }
        #expect(try pending(f).isEmpty)
        #expect(f.workers.count == 1)
    }

    @Test func dependenciesNeedCurrentVerifiedResultsAndRejectMissingOrCyclicEdges() throws {
        let f = try Fixture()
        let source = try f.assign("Source")
        let a = try f.assign("A"), b = try f.assign("B")
        try control(f, .dependencies(assignmentID: a.id, requires: [b.id]))
        for ids in [[a.id], [b.id], [source.id, source.id], [AssignmentID()]] {
            #expect(throws: OrchestrationError.self) { try control(f, .dependencies(assignmentID: b.id, requires: ids)) }
        }
        try control(f, .dependencies(assignmentID: b.id, requires: [source.id]))
        let worker = try #require(f.workers.first).turn.agent
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: "Checks passed", outcome: .passed), agent: worker, spaces: [])
        f.owner.finish(worker, result: .success("Reported"))
        try control(f, .dispatch)
        #expect(f.workers.count == 1, "A report isn't a verified result")
        _ = try f.owner.tool(.review(operationID: UUID(), assignmentID: source.id, attemptID: source.attemptID,
                                     evidence: "Confirmed", outcome: .passed), agent: f.lead, spaces: [])
        #expect(f.workers.last?.turn.assignment == b.id)
        f.owner.finish(try #require(f.workers.last).turn.agent, result: .failure(OrchestrationError("Failed")))
        #expect(f.workers.count == 2)
        #expect(try f.read().schedule?.first?.blockers.first?.contains("failed") == true)
        try control(f, .dependencies(assignmentID: a.id, requires: []))
        #expect(f.workers.last?.turn.assignment == a.id)
    }

    @Test func restartRetainsChoicesButNeverReplaysOrRevivesPendingWork() throws {
        let f = try Fixture()
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: "Mira", expertise: "Tests", initiative: nil,
                                     spaceID: f.space.id, title: "Check", prompt: "Verify", model: nil,
                                     schedule: .init(paused: true)), agent: f.lead, spaces: [f.space])
        let job = try #require(f.read().assignments.first)
        try control(f, .priority(assignmentID: job.id, value: 17))
        let replacement = OrchestratorOwner(directory: f.root.appendingPathComponent("orchestrators")) { _ in
            Issue.record("A restart must not dispatch")
        }
        replacement.setModels(ScratchServer.standInModels)
        let recovered = try replacement.request(.read(f.id))
        let item = try #require(recovered.schedule?.first)
        #expect(item.priority == 17 && item.paused && item.position == nil && item.phase == .stopped)
        let revision = try #require(recovered.leads.first?.revision)
        #expect(throws: OrchestrationError.self) {
            try replacement.request(.schedule(f.id, operationID: UUID(), expectedRevision: revision, action: .resume(assignmentID: job.id)))
        }
    }

    @Test func resumeAndDispatchNeverClearPersonStopOrHostHold() throws {
        for stop in [true, false] {
            let f = try Fixture()
            _ = try f.assign("Writer")
            let work = try f.assign("Pending")
            try control(f, .pause(assignmentID: work.id))
            if stop { _ = try f.send("stop") }
            else { f.owner.finish(try #require(f.workers.first).turn.agent, result: .failure(OrchestratorTurnFailure.exitUnconfirmed)) }
            #expect(throws: OrchestrationError.self) { try control(f, .resume(assignmentID: work.id)) }
            #expect(throws: OrchestrationError.self) { try control(f, .dispatch) }
            #expect(f.workers.count == 1)
            #expect(try f.read().schedule?.first(where: { $0.id == work.id })?.paused == true)
        }
    }

    @Test func leadStagesAndViewerResumesOverTheRealHostTransport() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost(orchestrators: true); defer { remote.stop() }
        let viewer = try await remote.typed(); defer { viewer.disconnect() }
        let folder = remote.host.dir.appendingPathComponent("atlas")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let space = Space(name: "Atlas", path: folder.path)
        try await remote.server.addSpace(space)
        let team = OrchestratorID()
        _ = try await viewer.orchestrators(.message(team, operationID: UUID(), expectedRevision: 0, text: "stall"))
        let host = remote.server
        try await eventually("live lead") { try await host.enqueue { host.orchestratorRuntime?.agents.count == 1 } }
        let agent = try #require(try await host.enqueue { host.orchestratorRuntime?.agents.first })
        let socket = try ExtensionClient(path: remote.host.socketPath); defer { socket.closeConnection() }
        try socket.send(.orchestrator(id: 1, agent: agent, request: .assign(operationID: UUID(), engineer: "Rowan", expertise: "QA",
            initiative: nil, spaceID: space.id, title: "Verify", prompt: "Check replay", model: nil, schedule: .init(paused: true))))
        guard case .orchestrator(1, _) = try await socket.reply() else { Issue.record("Lead couldn't stage work"); return }
        try await resumeStagedWork(on: viewer, team: team)
        try await eventually("resumed engineer reports") {
            try await viewer.orchestrators(.read(team)).assignments.first?.phase == .reported
        }
    }

    @MainActor private func resumeStagedWork(on viewer: RemoteHostClient, team: OrchestratorID) async throws {
        let client = OrchestratorClient(client: viewer)
        #expect(client.supportsScheduler)
        client.select(team)
        await client.refresh()
        let item = try #require(client.thread?.schedule?.first)
        #expect(item.paused && item.phase == .waiting)
        #expect(await client.schedule(.priority(assignmentID: item.id, value: 7)))
        #expect(await client.schedule(.dispatch))
        #expect(client.thread?.schedule?.first?.priority == 7 && client.thread?.assignments.first?.phase == .waiting)
        #expect(await client.schedule(.resume(assignmentID: item.id)))
        #expect(client.thread?.assignments.first?.phase == .running)
    }
}
