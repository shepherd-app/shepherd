import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A passed verdict whose own evidence ends on a failing test or nonzero exit is a mislabel.
/// A corrected pass that cites an earlier failure is still a pass.
@Suite("Orchestrator verdict consistency", .integrationTimeLimit)
struct OrchestratorVerdictConsistencyTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture

    @Test(arguments: [
        "FAIL: expected 170; got 100. The only test failed. Exit 1.",
        "Integration test failed before completing (exit 1).",
        "Tests run: 1, Failures: 0, Errors: 1, Skipped: 0",
        "ReplayTests FAILED: two notifications instead of one.",
        "Test run with 3 tests failed after 0.2 seconds",
        "Executed 5 tests, with 1 failure (0 unexpected)",
        "12 passed, 1 failed",
        "12 tests passed in module A.\nOverall: exited with code 2",
        "Previously exit 0 on the old branch. Now exit 1: expected 170, got 100.",
        "Rerun after the fix: the test still fails, exit 1",
        "No passing checks; still broken.",
        "swift test ** TEST FAILED **",
        "Earlier run passed. After the change: 1 failed",
        "Module A: 2 tests failed. Lint passed.",
        "Integration tests failed. Unit tests passed.",
        "✖ 2 failing. 7 passing.",
        "Test failed: assertion error. Output file saved successfully.",
        "Checks: exit 1. Upload: exit 0.",
        "Assertion failed. No other failures.",
        "Control: restored old alerts.sh. Tests failed, exit=1.",
        "Control: restored old alerts.sh. Tests failed, exit=1. Lint passed.",
        "Tests passed. Control: the old alerts.sh passed but the updated test failed, exit=1.",
        "Tests passed. Control: old alerts.sh failed, exit=1. Current test failed, exit=1.",
        "Control: the test failed on the old code. The updated suite still failed. Exit 1.",
        "Control: the old code passed. Final check: 2 failures, 3 passed.",
        "The script exits 1 if any case fails. Actual: exit=1.",
        "Tests passed. It exits 1 if any case fails. Actual: 1 failed.",
        "The script exits 1 if any case fails.",
        #"[ "$fail" -eq 0 ] || exit 1"#,
        "#!/bin/sh\nfail=0\n[ \"$fail\" = 0 ] || exit 1\nActual output: 1 failed\nexit=1",
        "Tests passed. The old script and new script both failed.",
        "The script exits 1 if any case fails. Expected PASS. Actual: FAIL.",
        "Tests failed. Final check: lint passed.",
        "Exit 0. Negative control: old script failed and new code failed too.",
        "PASS. Old version failed. Current build failed as well.",
        "Negative control: failed, exit=1. Current build: 1 failed, 3 passed.",
        "PASS. Negative control: old copy failed. The final check failed too.",
        "Control: tests failed on the old code. No passing checks.",
    ]) func endsInFailure(_ text: String) {
        #expect(EvidenceReading.endsInFailure(text), "\(text)")
    }

    @Test(arguments: [
        "Tests run: 1, Failures: 0, Errors: 0, Skipped: 0",
        "Command: `sh test.sh` → 6× PASS, exit=0 (6/6 pass).\nControl: the same tests against the old alerts.sh (copy in $TMPDIR) → order FAIL, exit=1.",
        "Run `sh test.sh`: actual passed=10 failed=0 / PASS, exit=0.\nRegression check: temporarily restored old alerts.sh -> passed=7 failed=3, exit=1; restored fix -> passed=10 failed=0, exit=0.",
        "The script exits 1 if any case fails. Expected all ok, PASS, exit 0. Actual: all 14 lines were ok, then PASS, exit=0.",
        "It exits 1 if any case fails.\nExpected: all ok, PASS, exit 0.\nActual: all 10 lines were ok, then PASS, exit=0.",
        "test.sh (source):\n#!/bin/sh\nfail=0\n[ \"$fail\" -eq 0 ] || exit 1\nActual output: PASS\nexit=0",
        "The script exits 1 if any case fails. Actual: PASS, exit=0.",
        "swift test: 12 tests, 0 failed. Exit 0.",
        "Tests: 8 passed, exit=0.\n5. Negative control (sent separately as progress): old script copied to tmp → 3 FAIL, FAILED, exit=1. Suite covers the bug.",
        "Previous version (copy in tmp): exit=1, FAIL subsep collision. Current `sh test.sh`: actual exit=0.",
        "Tests passed. The old version fails the new test as expected.",
        "Checked 170 on revision abc123; expected 170, actual 170.",
        "Executed 5 tests, with 0 failures (0 unexpected)",
        "Earlier the test failed with exit 1. After the fix the rerun passed, exit 0.",
        "Before the fix this exited 1; now exits 0.",
        "The first attempt failed (exit 1). Fixed the off-by-one, reran: all 12 tests passed. Exit 0.",
        "All 12 tests passed. The earlier exit 1 was a typo in my command.",
        "No tests failed. I reproduced the original failure first, then confirmed the fix.",
        "Checked that the test fails without the fix; with the fix it passes.",
        "Control (run first): the new tests against a copy of the OLD alerts.sh fail 3 cases.\nFinal check on the fixed code: sh test.sh printed\nPASS replay\nexit=0",
        "Regression proof: with the old alerts.sh temporarily restored, the new suite reported 3 failures.\nFinal run on the fixed code: passed=10 failed=0. Exit 0.",
        "",
    ]) func doesNotRejectFixedOrClearPasses(_ text: String) {
        #expect(!EvidenceReading.endsInFailure(text), "\(text)")
    }

    func report(_ f: Fixture, _ worker: AgentID, _ text: String, _ outcome: OrchestratorAssignment.Check? = .passed) throws {
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: text, outcome: outcome), agent: worker, spaces: [])
    }
    func review(_ f: Fixture, _ job: OrchestratorAssignment, _ text: String,
                _ outcome: OrchestratorAssignment.Check = .passed) throws {
        _ = try f.owner.tool(.review(operationID: UUID(), assignmentID: job.id, attemptID: job.attemptID,
                                     evidence: text, outcome: outcome), agent: f.lead, spaces: [])
    }

    @Test func engineerCannotReportAFinalFailureAsPassed() throws {
        let f = try Fixture(); let job = try f.assign("Kai"); let w = try #require(f.workers.first?.turn.agent)
        #expect(throws: OrchestrationError.self) {
            try report(f, w, "FAIL: expected 170; got 100. The only test failed. Exit 1.")
        }
        // The rejection does not end the attempt. An explicit failure still takes precedence.
        #expect(try f.read().assignments.first?.phase == .running)
        try report(f, w, "FAIL: expected 170; got 100. The only test failed. Exit 1.", .failed)
        f.owner.finish(w, result: .success("No passing checks; still broken."))
        #expect(throws: OrchestrationError.self) { try review(f, job, "I checked the result") }
        #expect(try f.read().assignments.first?.phase != .verified)
    }

    @Test func correctedPassThatCitesAnEarlierFailureIsAccepted() throws {
        let f = try Fixture(); let job = try f.assign("Kai"); let w = try #require(f.workers.first?.turn.agent)
        try report(f, w, "The first run failed with exit 1: expected 170, got 100. After the fix the rerun passed. Exit 0.")
        f.owner.finish(w, result: .success("Done"))
        try review(f, job, "Reread the rerun: it failed before the fix, then 12 tests passed with exit 0.")
        #expect(try f.read().assignments.first?.phase == .verified)
    }

    @Test func aLaterFailingReportDoesNotRideOnAnEarlierPass() throws {
        let f = try Fixture(); let job = try f.assign("Kai"); let w = try #require(f.workers.first?.turn.agent)
        try report(f, w, "Module A: 12 tests passed. Exit 0.")
        #expect(throws: OrchestrationError.self) { try report(f, w, "Module B: 1 failed, 4 passed. Exit 1.") }
        try report(f, w, "Module B: 1 failed, 4 passed. Exit 1.", .failed)
        try report(f, w, "Module B rerun: all passed. Exit 0.")
        f.owner.finish(w, result: .success("Done"))
        // A failure stays failed no matter how many passing reports follow it.
        #expect(try f.read().assignments.first?.check == .failed)
        #expect(throws: OrchestrationError.self) { try review(f, job, "Module A and B passed") }
    }

    @Test func lateFailureExplainsWhyPassingEvidenceWasDowngraded() throws {
        let f = try Fixture(); let job = try f.assign("Cyra")
        let worker = try #require(f.workers.first?.turn.agent)
        f.owner.finish(f.lead, result: .success("Verifying"))
        let receipt = try f.owner.tool(.evidence(operationID: UUID(), text: "13 tests passed", outcome: .passed), agent: worker, spaces: [])
        #expect(receipt.contains("Attempt check: passed"))
        f.owner.finish(worker, result: .success("A later full test run failed. Exit 1."))
        let result = try f.read()
        #expect(result.assignments.first?.check == .inconclusive)
        #expect(result.entries.contains { $0.kind == .failure && $0.assignmentID == job.id && $0.text.contains("final message") })
        guard case let .launch(lead) = f.effects.withValue({ $0.last }), lead.space == nil else {
            Issue.record("Missing review"); return
        }
        #expect(lead.prompt.contains("final message"))
        #expect(throws: OrchestrationError.self) {
            try f.owner.tool(.review(operationID: UUID(), assignmentID: job.id, attemptID: job.attemptID,
                                    evidence: "A subset passed", outcome: .passed), agent: lead.turn.agent, spaces: [])
        }
    }

    @Test func disputedCombinedEvidenceRequiresAFreshCurrentCheck() throws {
        let f = try Fixture(); let job = try f.assign("Cyra")
        let worker = try #require(f.workers.first?.turn.agent)
        f.owner.finish(f.lead, result: .success("Checking both changes"))
        #expect(throws: OrchestrationError.self) {
            try report(f, worker, "Atlas PASS. Beacon PASS.\nOther test suite: 7 passed, 4 failed. Exit 1.")
        }
        try report(f, worker, "Current: PASS, exit 0")
        f.owner.finish(worker, result: .success("Comparison included by mistake"))
        guard case let .launch(lead) = f.effects.withValue({ $0.last }), lead.space == nil else {
            Issue.record("Missing automatic review after disputed evidence"); return
        }
        #expect(lead.prompt.contains("orchestrator_follow_up"))
        #expect(lead.prompt.contains("CURRENT files only"))
        #expect(try f.read().assignments.first?.check == .inconclusive)
        #expect(throws: OrchestrationError.self) {
            try f.owner.tool(.review(operationID: UUID(), assignmentID: job.id, attemptID: job.attemptID,
                                    evidence: "Passed", outcome: .passed), agent: lead.turn.agent, spaces: [])
        }
    }

    @Test func aRejectedContradictionCannotLeaveAPriorPassInForce() throws {
        let f = try Fixture(); let job = try f.assign("Kai"); let w = try #require(f.workers.first?.turn.agent)
        try report(f, w, "Unit suite: 23 passed.")
        let conflict = OrchestratorTool.evidence(operationID: UUID(), text: "Integration: 2 tests failed. Exit 1.", outcome: .passed)
        for _ in 0..<2 {
            #expect(throws: OrchestrationError.self) { try f.owner.tool(conflict, agent: w, spaces: []) }
        }
        try report(f, w, "Lint passed.")
        f.owner.finish(w, result: .success("Done"))
        #expect(try f.read().assignments.first?.check != .passed)
        #expect(throws: OrchestrationError.self) { try review(f, job, "Read the successful unit results") }
        let evidence = try f.owner.request(.history(f.id, assignmentID: job.id, before: nil))
        #expect(evidence.entries.filter { $0.kind == .failure && $0.text.contains("2 tests failed") }.count == 1)
    }

    @Test func leadCannotPassOnEvidenceThatEndsInFailure() throws {
        let f = try Fixture(); let job = try f.assign("Kai"); let w = try #require(f.workers.first?.turn.agent)
        try report(f, w, "Checked 170 on revision abc123. Exit 0.")
        f.owner.finish(w, result: .success("Done"))
        #expect(throws: OrchestrationError.self) { try review(f, job, "Earlier exit 0, but the replay test failed. Exit 1.") }
        #expect(try f.read().assignments.first?.phase == .reported)
        try review(f, job, "The only failing test was a typo I fixed earlier. Reread the report: 170 matches, exit 0.")
        #expect(try f.read().assignments.first?.phase == .verified)
    }

    @Test func leadMayRecordTheFailureItself() throws {
        let f = try Fixture(); let job = try f.assign("Kai"); let w = try #require(f.workers.first?.turn.agent)
        try report(f, w, "Checked 170 on revision abc123. Exit 0.")
        f.owner.finish(w, result: .success("Done"))
        try review(f, job, "Replay test failed on my rerun. Exit 1.", .failed)
        #expect(try f.read().assignments.first?.phase == .failed)
    }
}
