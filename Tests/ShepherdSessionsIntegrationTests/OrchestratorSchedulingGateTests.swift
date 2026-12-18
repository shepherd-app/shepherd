import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// Which gate holds an engineer back. The reported case: in one Space, Fable runs, Astra waits for an
/// unavailable model, and a second Fable and an unpinned engineer stay queued.
@Suite("Orchestrator scheduling gates", .integrationTimeLimit)
struct OrchestratorSchedulingGateTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture

    private func assign(_ f: Fixture, _ name: String, in space: Space, model: String? = nil) throws {
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Scheduling", initiative: nil,
                                     spaceID: space.id, title: "Work for \(name)", prompt: "Do it", model: model),
                             agent: f.lead, spaces: [space])
    }

    private func phases(_ f: Fixture) throws -> [String: OrchestratorAssignment.Phase] {
        Dictionary(uniqueKeysWithValues: try f.read().assignments.map { ($0.title, $0.phase) })
    }

    @Test func oneSpaceSerializesWritersButAnUnavailableModelHoldsNothingBack() throws {
        let f = try Fixture()
        try assign(f, "Fable", in: f.space)
        try assign(f, "Astra", in: f.space, model: "stub/not-in-catalog")
        try assign(f, "Fable Two", in: f.space)
        try assign(f, "Unpinned", in: f.space)
        #expect(f.workers.map(\.turn.folder) == [f.space.path])
        #expect(try phases(f) == ["Work for Fable": .running, "Work for Astra": .waiting,
                                  "Work for Fable Two": .queued, "Work for Unpinned": .queued])

        // The only thing holding Fable Two is the Space's writer: its confirmed exit launches the next writer.
        f.owner.finish(try #require(f.workers.first).turn.agent, result: .success("Reported"))
        #expect(f.workers.count == 2)
        #expect(try phases(f)["Work for Fable Two"] == .running)
        #expect(try phases(f)["Work for Unpinned"] == .queued)
        #expect(try phases(f)["Work for Astra"] == .waiting)

        f.owner.finish(try #require(f.workers.last).turn.agent, result: .success("Reported"))
        #expect(f.workers.count == 3)
        #expect(try phases(f)["Work for Unpinned"] == .running)
        #expect(try phases(f)["Work for Astra"] == .waiting, "An unavailable exact model never falls back")
    }

    @Test func separateSpacesRunAtOnceWhileAnotherWaitsForItsModel() throws {
        let f = try Fixture()
        let other = Space(name: "Borealis", path: f.root.appendingPathComponent("Borealis").path)
        try FileManager.default.createDirectory(atPath: other.path, withIntermediateDirectories: false)
        try assign(f, "Astra", in: f.space, model: "stub/not-in-catalog")
        try assign(f, "Fable", in: f.space)
        try assign(f, "Unpinned", in: other)
        #expect(Set(f.workers.map(\.turn.folder)) == [f.space.path, other.path])
        #expect(try phases(f) == ["Work for Astra": .waiting, "Work for Fable": .running, "Work for Unpinned": .running])
    }
}
