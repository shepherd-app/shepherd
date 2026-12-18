import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// Read-only assignments: the lead's explicit choice, stored on the assignment, lets reviews and
/// investigations run beside a Space's one writer. Writers keep their exclusion exactly.
@Suite("Orchestrator read-only assignments", .integrationTimeLimit)
struct OrchestratorReadOnlyTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture
    typealias Restarted = OrchestratorWriterExclusionTests.Restarted

    private func assign(_ f: Fixture, _ name: String, in space: Space? = nil, readOnly: Bool? = nil, model: String? = nil) throws {
        let space = space ?? f.space
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Review", initiative: nil, spaceID: space.id,
                                     title: "Work for \(name)", prompt: "Look", model: model, readOnly: readOnly),
                             agent: f.lead, spaces: [space])
    }

    private func job(_ f: Fixture, _ name: String) throws -> OrchestratorAssignment {
        try #require(try f.read().assignments.first { $0.title == "Work for \(name)" })
    }

    private func launches(_ f: Fixture, _ name: String) throws -> [OrchestratorOwner.Launch] {
        let id = try job(f, name).id
        return f.workers.filter { $0.turn.assignment == id }
    }

    private func space(_ f: Fixture, _ name: String) throws -> Space {
        let space = Space(name: name, path: f.root.appendingPathComponent(name).path)
        try FileManager.default.createDirectory(atPath: space.path, withIntermediateDirectories: false)
        return space
    }

    @Test func readersRunBesideOneWriterAndASecondWriterWaitsForItsExit() throws {
        let f = try Fixture()
        try assign(f, "Fable")
        try assign(f, "Reva", readOnly: true)
        try assign(f, "Quill", readOnly: true)
        try assign(f, "Fable Two")
        #expect(f.workers.count == 3)
        #expect(try [job(f, "Fable"), job(f, "Reva"), job(f, "Quill")].allSatisfy { $0.phase == .running })
        let waiting = try job(f, "Fable Two")
        #expect(waiting.phase == .queued)
        #expect(waiting.detail == "Waiting for Fable to finish writing in this folder. One writer at a time; read-only work is not held.")
        #expect(try launches(f, "Reva").map(\.readOnly) == [true])
        #expect(try launches(f, "Fable").map(\.readOnly) == [false])
        #expect(try launches(f, "Reva").first?.prompt.contains("This assignment is read-only") == true)
        #expect(try launches(f, "Fable").first?.prompt.contains("read-only") == false)

        f.owner.finish(try #require(launches(f, "Reva").first).turn.agent, result: .success("Read"))
        #expect(f.workers.count == 3, "A reader's exit releases no writer")
        f.owner.finish(try #require(launches(f, "Fable").first).turn.agent, result: .success("Wrote"))
        #expect(try job(f, "Fable Two").phase == .running)
        try assign(f, "Late", readOnly: true)
        #expect(try job(f, "Late").phase == .running)
    }

    @Test func aMissingModelWaitsWithoutHoldingReadersOrTheWriter() throws {
        let f = try Fixture()
        try assign(f, "Astra", model: "stub/not-in-catalog")
        try assign(f, "Astra Reader", readOnly: true, model: "stub/not-in-catalog")
        try assign(f, "Fable")
        try assign(f, "Reva", readOnly: true)
        #expect(try job(f, "Astra").phase == .waiting)
        #expect(try job(f, "Astra Reader").phase == .waiting)
        #expect(try job(f, "Fable").phase == .running)
        #expect(try job(f, "Reva").phase == .running)
        #expect(try launches(f, "Astra").isEmpty && launches(f, "Astra Reader").isEmpty)
    }

    @Test func aFollowUpKeepsReadOnlyAndAStopEndsReadersToo() throws {
        let f = try Fixture()
        try assign(f, "Fable")
        try assign(f, "Reva", readOnly: true)
        let first = try #require(launches(f, "Reva").first)
        f.owner.finish(first.turn.agent, result: .success("Read"))
        let settled = try job(f, "Reva")
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: settled.id, prompt: "Again", model: nil), agent: f.lead, spaces: [f.space])
        let again = try #require(launches(f, "Reva").last)
        #expect(again.readOnly && again.turn.attempt != first.turn.attempt)
        #expect(try job(f, "Reva").readOnly == true)

        _ = try f.send("stop")
        let writer = try #require(launches(f, "Fable").first).turn.agent
        let stops = f.effects.withValue { $0.compactMap { if case let .stop(agent) = $0 { agent } else { nil } } }
        #expect(stops.contains(writer) && stops.contains(again.turn.agent))
        f.owner.finish(writer, result: .success("late"))
        f.owner.finish(again.turn.agent, result: .success("late"))
        #expect(try f.read().assignments.allSatisfy { $0.phase == .stopped })
    }

    @Test func afterARestartAnUnknownReaderHoldsNoFolderButAnUnknownWriterStillDoes() throws {
        let f = try Fixture()
        let other = try space(f, "Borealis")
        try assign(f, "Reva", readOnly: true)
        try assign(f, "Fable", in: other)
        #expect(f.workers.count == 2)

        let next = Restarted(f)
        let stored = try next.owner.request(.read(f.id)).assignments
        #expect(stored.map(\.phase) == [.unknown, .unknown])
        #expect(stored.map(\.readOnly) == [true, nil])

        let kai = try next.assign("Kai", in: f.space)
        #expect(try next.owner.request(.read(kai)).assignments.map(\.phase) == [.running])
        let mira = try next.assign("Mira", in: other)
        let held = try #require(try next.owner.request(.read(mira)).assignments.first)
        #expect(held.phase == .queued && held.detail == "Waiting for earlier writer to stop")
    }

    @Test func aReaderReconcilesAfterRestartAndItsFollowUpStillRunsBesideAWriter() throws {
        let f = try Fixture()
        try assign(f, "Reva", readOnly: true)
        let first = try #require(f.workers.first)
        let work = try #require(first.turn.assignment)
        let next = Restarted(f)
        let writer = try next.assign("Kai", in: f.space)
        let blocked = try next.assign("Mira", in: f.space)
        #expect(next.workers.map(\.team) == [writer])
        next.owner.confirmedExit(work, marker: first.marker)
        let recovered = try next.owner.request(.read(f.id))
        #expect(recovered.assignments.first?.phase == .stopped)
        #expect(recovered.assignments.first?.detail == "Reader exited; result unknown")
        let revision = try #require(recovered.leads.first?.revision)
        _ = try next.owner.request(.message(f.id, operationID: UUID(), expectedRevision: revision, text: "Review again"))
        let lead = try #require(next.launches.last { $0.team == f.id && $0.space == nil })
        _ = try next.owner.tool(.followUp(operationID: UUID(), assignmentID: work, prompt: "Repeat", model: nil),
                                agent: lead.turn.agent, spaces: [f.space])
        let again = try #require(next.workers.last)
        #expect(again.turn.assignment == work && again.turn.attempt != first.turn.attempt && again.readOnly)
        #expect(try next.owner.request(.read(blocked)).assignments.map(\.phase) == [.queued])
    }

    @Test func olderAssignmentsAndToolCallsAreWriters() throws {
        let legacy = #"{"assign":{"operationID":"\#(UUID().uuidString)","engineer":"R","expertise":"x","spaceID":"\#(SpaceID().rawValue)","title":"t","prompt":"p"}}"#
        guard case let .assign(_, _, _, _, _, _, _, _, readOnly, thinking, isolated, _) = try JSONDecoder().decode(OrchestratorTool.self, from: Data(legacy.utf8)) else {
            Issue.record("Expected an assignment"); return
        }
        #expect(readOnly == nil && thinking == nil && isolated == nil)
        let job = OrchestratorAssignment(engineerID: EngineerID(), spaceID: SpaceID(), title: "t")
        let encoded = try JSONEncoder().encode(job)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("readOnly"))
        let decoded = try JSONDecoder().decode(OrchestratorAssignment.self, from: encoded)
        #expect(!decoded.isReadOnly && decoded.isolated == nil && decoded.worktree == nil)
    }

    @Test func theReadOnlyProfileNeverGrantsTheSpace() {
        let reader = OrchestratorWriteScope.profile(readOnly: true)
        #expect(!reader.contains(#"(allow file-write* (subpath (param "SPACE"))"#))
        #expect(reader.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(#"(deny file-write* (subpath (param "SPACE")) (with no-log))"#))
        #expect(OrchestratorWriteScope.profile(readOnly: false).contains(#"(allow file-write* (subpath (param "SPACE"))"#))
    }
}
