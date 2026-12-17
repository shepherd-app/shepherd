import Foundation
import Testing
import ShepherdCore

@Suite("Orchestrator model learning")
struct OrchestratorLearningTests {
    private let models = ["a/fast", "b/deep", "c/new"]
    private let task = "Fix the flaky notification replay test"

    private func evidenceCount(_ learning: OrchestratorLearning) throws -> Int {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(learning)) as? [String: Any]
        return (object?["evidence"] as? [Any])?.count ?? -1
    }

    private func record(_ learning: inout OrchestratorLearning, _ model: String, _ verified: Bool,
                        task: String? = nil, assignment: AssignmentID = .init(), attempt: AttemptID = .init()) {
        learning.record(assignment: assignment, attempt: attempt, task: task ?? self.task, model: model, verified: verified)
    }

    @Test func noEvidenceKeepsTheOrderGivenAndDropsDuplicates() {
        let learning = OrchestratorLearning()
        #expect(learning.suggestions(for: task, available: ["b", "a", "b", "c"]) == ["b", "a", "c"])
        #expect(learning.suggestions(for: task, available: []) == [])
    }

    @Test func verifiedResultsOnSimilarWorkRankAheadAndUnknownSitsBetween() {
        var learning = OrchestratorLearning()
        record(&learning, "b/deep", true)
        record(&learning, "b/deep", true)
        record(&learning, "a/fast", false)
        #expect(learning.suggestions(for: "notification replay timing", available: models) == ["b/deep", "c/new", "a/fast"])
    }

    @Test func unrelatedWorkIsNotEvidence() {
        var learning = OrchestratorLearning()
        record(&learning, "b/deep", true, task: "Redesign the sidebar spacing")
        #expect(learning.suggestions(for: task, available: models) == models)
    }

    @Test func oneResultIsNotAVerdict() {
        var learning = OrchestratorLearning()
        record(&learning, "a/fast", true)
        for _ in 0..<5 { record(&learning, "b/deep", true) }
        // One success beats the unknown model but not five.
        #expect(learning.suggestions(for: task, available: models) == ["b/deep", "a/fast", "c/new"])
    }

    @Test func recentWorkOutweighsOld() {
        var learning = OrchestratorLearning()
        for _ in 0..<4 { record(&learning, "a/fast", true) }
        for _ in 0..<4 { record(&learning, "a/fast", false) }
        for _ in 0..<4 { record(&learning, "b/deep", false) }
        for _ in 0..<40 { record(&learning, "c/new", true, task: "unrelated cleanup chore") }
        for _ in 0..<4 { record(&learning, "b/deep", true) }
        #expect(learning.suggestions(for: task, available: ["a/fast", "b/deep"]).first == "b/deep")
    }

    @Test func theSameAttemptIsOneResultAndTheLatestVerdictStands() throws {
        var learning = OrchestratorLearning()
        let assignment = AssignmentID(), attempt = AttemptID()
        for _ in 0..<10 { record(&learning, "a/fast", true, assignment: assignment, attempt: attempt) }
        #expect(try evidenceCount(learning) == 1)
        #expect(learning.suggestions(for: task, available: ["c/new", "a/fast"]) == ["a/fast", "c/new"])
        // A change invalidated the check: the same attempt now counts against its model, once.
        record(&learning, "b/other", true, assignment: assignment, attempt: attempt)
        record(&learning, "a/fast", false, assignment: assignment, attempt: attempt)
        #expect(try evidenceCount(learning) == 1)
        #expect(learning.suggestions(for: task, available: ["a/fast", "b/other", "c/new"]) == ["b/other", "c/new", "a/fast"])
    }

    @Test func aRescueDoesNotCreditTheModelThatFailed() {
        var learning = OrchestratorLearning()
        let assignment = AssignmentID()
        record(&learning, "a/fast", false, assignment: assignment)
        // The same model's correction verifies; the failure it already counted is not cancelled.
        record(&learning, "a/fast", true, assignment: assignment)
        #expect(learning.suggestions(for: task, available: ["a/fast", "c/new"]) == ["c/new", "a/fast"])
    }

    @Test func aRescuerEarnsLessThanFirstTryWorkButTheFirstFailureStands() {
        var learning = OrchestratorLearning()
        let assignment = AssignmentID()
        record(&learning, "a/fast", false, assignment: assignment)
        record(&learning, "b/deep", true, assignment: assignment)
        record(&learning, "c/new", true)
        // c/new verified first try; b/deep only finished a/fast's work; a/fast failed.
        #expect(learning.suggestions(for: task, available: models) == ["c/new", "b/deep", "a/fast"])
    }

    @Test func aFailedRescueIsNotHeldAgainstTheRescuer() {
        var learning = OrchestratorLearning()
        let assignment = AssignmentID()
        record(&learning, "a/fast", false, assignment: assignment)
        record(&learning, "b/deep", false, assignment: assignment)
        #expect(learning.suggestions(for: task, available: ["a/fast", "b/deep"]) == ["b/deep", "a/fast"])
    }

    @Test func aFollowUpAfterVerifiedWorkIsOrdinaryEvidence() {
        var learning = OrchestratorLearning()
        let assignment = AssignmentID()
        record(&learning, "a/fast", true, assignment: assignment)
        record(&learning, "b/deep", true, assignment: assignment)
        // Neither is a rescue: both count as ordinary verified results, ahead of an unknown model.
        #expect(learning.suggestions(for: task, available: ["c/new", "a/fast", "b/deep"]).last == "c/new")
    }

    @Test func onlyAvailableModelsAreSuggestedAndBlankModelsAreIgnored() {
        var learning = OrchestratorLearning()
        record(&learning, "gone/model", true)
        record(&learning, "  ", true)
        record(&learning, "b/deep", false)
        #expect(learning.suggestions(for: task, available: ["b/deep", "c/new"]) == ["c/new", "b/deep"])
    }

    @Test func evidenceIsBoundedAndSurvivesEncoding() throws {
        var learning = OrchestratorLearning()
        for _ in 0..<(OrchestratorLearning.capacity + 50) { record(&learning, "a/fast", true) }
        #expect(try evidenceCount(learning) == OrchestratorLearning.capacity)
        let decoded = try JSONDecoder().decode(OrchestratorLearning.self, from: JSONEncoder().encode(learning))
        #expect(decoded == learning)
    }

    @Test func eachTeamLearnsOnlyFromItsOwnValue() {
        var first = OrchestratorLearning()
        let second = OrchestratorLearning()
        record(&first, "b/deep", true)
        #expect(second.suggestions(for: task, available: models) == models)
    }
}

@Suite("Orchestrator call provenance")
struct OrchestratorCallLedgerTests {
    private func call(_ attempt: AttemptID, _ entry: String, requested: String = "a/fast", actual: String? = "a/fast") -> OrchestratorModelCall {
        OrchestratorModelCall(attempt: attempt, entry: entry, requested: requested, actual: actual)
    }

    @Test func aCopiedEntryIsNotACallOfTheNewAttempt() {
        var ledger = OrchestratorCallLedger()
        let first = AttemptID(), second = AttemptID()
        let original = ledger.record(call(first, "e1", actual: "b/deep"))
        let copy = ledger.record(call(second, "e1", actual: "c/new"))
        #expect(original)
        #expect(!copy)
        #expect(ledger.calls.count == 1)
        #expect(ledger.model(for: second) == nil)
        #expect(ledger.model(for: first) == "b/deep")
    }

    @Test func theAnsweringModelIsCreditedNotTheRequestedOne() {
        var ledger = OrchestratorCallLedger()
        let attempt = AttemptID()
        ledger.record(call(attempt, "e1", requested: "a/fast", actual: "b/deep"))
        ledger.record(call(attempt, "e2", requested: "a/fast", actual: "b/deep"))
        #expect(ledger.model(for: attempt) == "b/deep")
        #expect(ledger.substitutions(for: attempt).count == 2)
    }

    @Test func mixedOrUnknownAnswersAreNotEvidenceForAnyModel() {
        var ledger = OrchestratorCallLedger()
        let mixed = AttemptID(), unknown = AttemptID()
        ledger.record(call(mixed, "m1", actual: "a/fast"))
        ledger.record(call(mixed, "m2", actual: "b/deep"))
        ledger.record(call(unknown, "u1", actual: "a/fast"))
        ledger.record(call(unknown, "u2", actual: nil))
        #expect(ledger.model(for: mixed) == nil)
        #expect(ledger.model(for: unknown) == nil)
        #expect(ledger.model(for: AttemptID()) == nil)
    }

    @Test func aMatchingCallIsNotASubstitution() {
        var ledger = OrchestratorCallLedger()
        let attempt = AttemptID()
        ledger.record(call(attempt, "e1"))
        #expect(ledger.substitutions(for: attempt).isEmpty)
    }
}
