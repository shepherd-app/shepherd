import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Negative acceptance probes", .integrationTimeLimit)
struct OrchestratorNegativeProbe {
    @Test func failedEvidenceCannotBeDeclaredVerified() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        let work = try f.assign("Rowan")
        let turn = try #require(f.workers.first).turn
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: "ReplayTests FAILED: two notifications instead of one."), agent: turn.agent, spaces: [])
        f.owner.finish(turn.agent, result: .success("I could not fix it. ReplayTests failed."))
        _ = try? f.owner.tool(.review(operationID: UUID(), assignmentID: work.id, attemptID: work.attemptID, evidence: "The only test failed."), agent: f.lead, spaces: [])
        let phase = try #require(f.read().assignments.first).phase
        #expect(phase != .verified)
    }
    @Test func uncertainWriterCannotBeReplacedWithoutReconciliation() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        _ = try f.assign("Rowan")
        let existing = try #require(f.workers.first)
        let effects = Locked<[OrchestratorOwner.Effect]>([])
        let newOwner = OrchestratorOwner(directory: f.root.appendingPathComponent("orchestrators")) { event in effects.withValue { $0.append(event) } }
        newOwner.setModels(ScratchServer.standInModels)
        let snapshot = try newOwner.request(.read(f.id))
        #expect(snapshot.assignments.first?.phase == .unknown)
        let second = OrchestratorID()
        _ = try newOwner.request(.message(second, operationID: UUID(), expectedRevision: 0, text: "Investigate another bug"))
        guard case let .launch(lead) = effects.withValue({ $0.last }) else { Issue.record("No lead");return }
        _ = try? newOwner.tool(.assign(operationID: UUID(), engineer: "Kai", expertise: "Delivery", initiative: nil, spaceID: f.space.id, title: "Inspect delivery", prompt: "Inspect", model: nil), agent: lead.turn.agent, spaces: [f.space])
        let overlapping = effects.withValue { events in events.contains { event in
            guard case let .launch(turn) = event else { return false }
            return turn.space != nil && turn.turn.folder == existing.turn.folder
        }}
        #expect(!overlapping)
    }
}
