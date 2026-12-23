import Foundation
import Testing
import SQLite3
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A deterministic process adapter lets these tests hold a delivery at the precise boundary a
/// stop, missing model or late worker callback races. The store and folder reservations are real.
@Suite("Orchestrator owner", .integrationTimeLimit)
struct OrchestratorOwnerTests {
    final class Fixture {
        let root: URL
        let owner: OrchestratorOwner
        let effects = Locked<[OrchestratorOwner.Effect]>([])
        let id = OrchestratorID()
        let space: Space
        let lead: AgentID

        init(on disk: ScratchDisk = .process) throws {
            root = try makeScratchDirectory("team", on: disk)
            let effects = effects
            owner = OrchestratorOwner(directory: root.appendingPathComponent("orchestrators")) { effect in
                effects.withValue { $0.append(effect) }
            }
            space = Space(name: "Atlas", path: root.appendingPathComponent("Atlas").path)
            try FileManager.default.createDirectory(atPath: space.path, withIntermediateDirectories: false)
            owner.setModels(ScratchServer.standInModels)
            _ = try owner.request(.message(id, operationID: UUID(), expectedRevision: 0, text: "Investigate notifications"))
            guard case let .launch(launch) = effects.withValue({ $0.first }) else { throw OrchestrationError("No lead") }
            lead = launch.turn.agent
        }

        deinit { try? FileManager.default.removeItem(at: root) }
        var workers: [OrchestratorOwner.Launch] {
            effects.withValue { effects in
                effects.compactMap { if case let .launch(launch) = $0, launch.space != nil { return launch }; return nil }
            }
        }
        func read() throws -> OrchestratorResult { try owner.request(.read(id)) }
        func send(_ text: String) throws -> OrchestratorResult {
            let revision = try #require(read().leads.first?.revision)
            return try owner.request(.message(id, operationID: UUID(), expectedRevision: revision, text: text))
        }
        @discardableResult func assign(_ name: String, group: String? = nil, model: String? = nil) throws -> OrchestratorAssignment {
            _ = try owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Replay handling", initiative: group,
                                       spaceID: space.id, title: "Fix duplicate alerts", prompt: "Check replay", model: model),
                               agent: lead, spaces: [space])
            return try #require(read().assignments.last)
        }
    }

    @Test func twoLeadsInOneSpaceNeverShareAWriterOrPrivateTeamHistory() throws {
        let f = try Fixture()
        let original = try f.assign("Rowan", model: "stub/model-b")
        let first = try #require(f.workers.first)
        let token = "NovemberReproduction"
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: token), agent: first.turn.agent, spaces: [])
        let second = OrchestratorID()
        _ = try f.owner.request(.message(second, operationID: UUID(), expectedRevision: 0, text: "Investigate a crash"))
        guard case let .launch(lead) = f.effects.withValue({ $0.last }) else { Issue.record("Missing second lead"); return }
        #expect(lead.team == second)
        let assign = OrchestratorTool.assign(operationID: UUID(), engineer: "Rowan", expertise: "Crash reports",
                                              initiative: nil, spaceID: f.space.id, title: original.title, prompt: "Trace crash", model: nil)
        let receipt = try f.owner.tool(assign, agent: lead.turn.agent, spaces: [f.space])
        #expect(try f.owner.tool(assign, agent: lead.turn.agent, spaces: [f.space]) == receipt)
        #expect(f.workers.count == 1)
        #expect(try f.owner.request(.read(second)).assignments.map(\.phase) == [.queued])
        #expect(try f.owner.tool(.recall(query: token), agent: f.lead, spaces: []).contains(token))
        #expect(try !f.owner.tool(.recall(query: token), agent: lead.turn.agent, spaces: []).contains(token))
        #expect(throws: OrchestrationError.self) {
            try f.owner.request(.history(second, assignmentID: original.id, before: nil))
        }
        f.owner.finish(first.turn.agent, result: .success("Reported"))
        let other = try #require(f.workers.last)
        #expect(f.workers.count == 2 && other.team == second)
        #expect(!other.prompt.contains(token))
        #expect(try f.owner.request(.read(second)).engineers.first?.id != original.engineerID)
    }

    @Test func thirtyIndependentFoldersCanRunWhileASharedWriterWaitsAndStopCancelsTheQueue() throws {
        let f = try Fixture()
        for i in 0..<30 {
            let dir = f.root.appendingPathComponent("Space-\(i)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            let space = Space(name: "Atlas \(i)", path: dir.path)
            let command = OrchestratorTool.assign(operationID: UUID(), engineer: "Engineer \(i)", expertise: "Investigation",
                                                  initiative: nil, spaceID: space.id, title: "Replay \(i)", prompt: "Inspect", model: nil)
            _ = try f.owner.tool(command, agent: f.lead, spaces: [space])
            if i == 0 {
                _ = try f.owner.tool(.assign(operationID: UUID(), engineer: "Reviewer", expertise: "Review", initiative: nil,
                                             spaceID: space.id, title: "Review", prompt: "Verify", model: nil), agent: f.lead, spaces: [space])
            }
        }
        let before = try f.read()
        #expect(before.leads.first?.working == 30)
        #expect(before.assignments.filter { $0.phase == .queued }.map(\.title) == ["Review"])
        #expect(Set(f.workers.map(\.turn.folder)).count == 30)
        _ = try f.send("stop")
        for worker in f.workers { f.owner.finish(worker.turn.agent, result: .success("Late result")) }
        #expect(f.workers.count == 30)
        let after = try f.read()
        #expect(after.assignments.count == 31 && after.assignments.allSatisfy { $0.phase == .stopped })
        #expect(after.leads.first?.working == 0)
    }

    @Test func progressDoesNotInvalidateADraftButANewerDirectionDoes() throws {
        let f = try Fixture()
        let revision = try #require(f.read().leads.first?.revision)
        _ = try f.assign("Mira")
        let worker = try #require(f.workers.first?.turn.agent)
        f.owner.recordActivity(worker, kind: .usage, detail: "101 output")
        let instruction = OrchestratorRequest.message(f.id, operationID: UUID(), expectedRevision: revision, text: "Prioritize delivery.")
        _ = try f.owner.request(instruction)
        #expect(throws: OrchestrationError.self) {
            try f.owner.request(.message(f.id, operationID: UUID(), expectedRevision: revision, text: "Prioritize search."))
        }
        _ = try f.owner.request(instruction)
        #expect(try f.read().entries.filter { $0.text == "Prioritize delivery." }.count == 1)
    }

    @Test func stopsWinOverNewProgressAndCancellationNeverGrantsReview() throws {
        let f = try Fixture()
        let work = try f.assign("Rowan", group: "Replay")
        let worker = try #require(f.workers.first?.turn.agent)
        _ = try f.assign("Taylor", group: "Sounds")
        #expect(f.workers.count == 1)
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: "one alert", outcome: .passed), agent: worker, spaces: [])
        _ = try f.owner.request(.message(f.id, operationID: UUID(), expectedRevision: 1, text: "Stop Replay"))
        #expect(f.effects.withValue { $0.contains { if case .stop(worker) = $0 { true } else { false } } })
        #expect(throws: OrchestrationError.self) { try f.owner.tool(.progress(operationID: UUID(), text: "late"), agent: worker, spaces: []) }
        f.owner.finish(worker, result: .success("too late"))
        #expect(try f.read().assignments.map(\.phase) == [.stopped, .running])
        #expect(f.workers.count == 2)
        #expect(throws: OrchestrationError.self) { try f.owner.tool(.review(operationID: UUID(), assignmentID: work.id, attemptID: work.attemptID, evidence: "late", outcome: .passed), agent: f.lead, spaces: []) }
        #expect(throws: OrchestrationError.self) { try f.assign("Rowan", group: "replay") }
        _ = try f.send("Resume Replay")
        #expect(f.workers.count == 2, "Resume alone does not replay cancelled work")
    }

    @Test func aFailedStopCommitInterruptsLiveWorkAndBlocksNewLaunches() throws {
        let f = try Fixture()
        try f.assign("Rowan")
        let worker = try #require(f.workers.first?.turn.agent)
        let path = f.root.appendingPathComponent("orchestrators").appendingPathComponent(OrchestratorStore.fileName).path
        var connection: OpaquePointer?
        try #require(sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        try #require(sqlite3_exec(connection, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        #expect(throws: OrchestratorStoreError.self) { try f.send("Stop") }
        try #require(sqlite3_exec(connection, "ROLLBACK", nil, nil, nil) == SQLITE_OK)
        let interrupted = f.effects.withValue { effects in
            effects.compactMap { if case let .stop(id) = $0 { return id }; return nil }
        }
        #expect(Set(interrupted) == [f.lead, worker])
        #expect(throws: OrchestrationError.self) { try f.assign("Morgan") }
        #expect(f.workers.count == 1)
    }

    @Test func disableRequiresStoppingEvenWhenOnlyWaitingForAModel() throws {
        let f = try Fixture()
        #expect(try f.assign("Rowan", model: "stub/unavailable").phase == .waiting)
        f.owner.finish(f.lead, result: .success("Waiting on Rowan"))
        #expect(f.workers.isEmpty)
        #expect(throws: OrchestrationError.self) { try f.owner.requireIdle() }
        _ = try f.send("Stop")
        try f.owner.requireIdle()
    }

    @Test func modelHoldCannotBeReplacedByALeadCorrection() throws {
        let f = try Fixture()
        let job = try f.assign("Rowan", model: "stub/unavailable")
        #expect(throws: OrchestrationError.self) {
            try f.owner.tool(.followUp(operationID: UUID(), assignmentID: job.id, prompt: "Try again",
                                      model: "stub/model-a"), agent: f.lead, spaces: [f.space])
        }
        #expect(try f.read().assignments == [job])
        #expect(f.workers.isEmpty)
    }

    @Test func unavailableModelWaitsWithoutBlockingOtherWorkAndCannotWakeAfterStop() throws {
        let f = try Fixture()
        #expect(try f.assign("Rowan", group: "Search", model: "stub/future").phase == .waiting)
        #expect(try f.assign("Taylor").phase == .running)
        _ = try f.send("stop Search")
        let worker = try #require(f.workers.last?.turn.agent)
        f.owner.finish(worker, result: .success("Reported"))
        f.owner.setModels(.init(models: ["stub/model-a", "stub/future"], defaultModel: "stub/model-a"))
        #expect(f.workers.count == 1)
        #expect(try f.read().assignments.map(\.phase) == [.stopped, .reported])
    }

    @Test func activityStaysOutOfLeadChatAndLinksToTheRightAssignment() throws {
        let f = try Fixture()
        let work = try f.assign("Rowan")
        let worker = try #require(f.workers.last?.turn.agent)
        f.owner.recordActivity(worker, kind: .file, detail: "Atlas/Reconnect.swift")
        f.owner.recordActivity(worker, kind: .usage, detail: "stub/model-b · 512 input · 32 output")
        let snapshot = try f.read()
        let activity = try #require(snapshot.activity)
        #expect(activity.map(\.kind) == [.file, .usage])
        #expect(activity.allSatisfy { $0.assignmentID == work.id && $0.attemptID == work.attemptID })
        #expect(!snapshot.entries.contains { $0.kind == .file || $0.kind == .usage })
        let detail = try f.owner.request(.history(f.id, assignmentID: work.id, before: nil))
        #expect(detail.entries.suffix(2).map(\.id) == activity.map(\.id))
    }

    @Test func returningEngineerGetsReviewedEvidenceNotOldInstructions() throws {
        let f = try Fixture()
        let original = try f.assign("Rowan", model: "stub/model-b")
        let worker = try #require(f.workers.last?.turn.agent)
        f.owner.observe(worker, model: "stub/model-b")
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: "Raw output not for the next task", outcome: .passed), agent: worker, spaces: [])
        f.owner.finish(worker, result: .success("Ready for review"))
        _ = try f.owner.tool(.review(operationID: UUID(), assignmentID: original.id, attemptID: original.attemptID,
                                     evidence: "Notification IDs are stable on reconnect.", outcome: .passed), agent: f.lead, spaces: [])
        let next = try f.assign("Rowan")
        let launch = try #require(f.workers.last)
        #expect(next.engineerID == original.engineerID)
        #expect(next.model == "stub/model-b", "Recent verified work should inform selection on a similar task")
        #expect(launch.turn.session != original.id.rawValue)
        #expect(launch.prompt.contains("Notification IDs are stable on reconnect."))
        #expect(!launch.prompt.contains("Raw output"))
        #expect(launch.prompt.components(separatedBy: "Check replay").count == 2)
    }

    @Test func correctingAnEarlyResultDoesNotAskTheLeadToReviewWorkStillRunning() throws {
        let f = try Fixture()
        let work = try f.assign("Rowan")
        let first = try #require(f.workers.first?.turn.agent)
        f.owner.finish(first, result: .success("First result"))
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: work.id, prompt: "Correct the test", model: nil),
                             agent: f.lead, spaces: [f.space])
        f.owner.finish(f.lead, result: .success("Rechecking"))
        func reviews() -> [OrchestratorOwner.Launch] {
            f.effects.withValue { events in
                events.compactMap { if case let .launch(launch) = $0, launch.turn.reviewEvent { return launch }; return nil }
            }
        }
        #expect(reviews().isEmpty)
        let second = try #require(f.workers.last)
        f.owner.finish(second.turn.agent, result: .success("Corrected result"))
        #expect(reviews().count == 1)
        #expect(reviews().first?.prompt.contains("Corrected result") == true)
        #expect(reviews().first?.prompt.contains("First result") == false)
    }

    @Test func pendingReviewCanFinishAfterIndependentChecks() throws {
        let f = try Fixture()
        let author = try f.assign("Soren")
        let verifier = try f.assign("Rhea")
        for i in 0..<2 {
            let worker = try #require(f.workers.last)
            _ = try f.owner.tool(.evidence(operationID: UUID(), text: "Case \(i) passed", outcome: .passed),
                                 agent: worker.turn.agent, spaces: [])
            f.owner.finish(worker.turn.agent, result: .success("Checked case \(i)"))
            if i == 0 {
                _ = try f.owner.tool(.review(operationID: UUID(), assignmentID: author.id, attemptID: author.attemptID,
                                             evidence: "Awaiting independent checks", outcome: .inconclusive), agent: f.lead, spaces: [])
                #expect(try f.read().assignments.first?.phase == .reported)
                f.owner.finish(f.lead, result: .success("Awaiting verification"))
            }
        }
        guard case let .launch(review) = f.effects.withValue({ $0.last }) else { Issue.record("No review"); return }
        for job in [verifier, author] {
            _ = try f.owner.tool(.review(operationID: UUID(), assignmentID: job.id, attemptID: job.attemptID,
                                         evidence: "Checked both cases", outcome: .passed), agent: review.turn.agent, spaces: [])
        }
        #expect(try f.read().assignments.map(\.phase) == [.verified, .verified])
    }

    @Test func reviewingOnlyTheVerifierWakesTheLeadOnceForTheAuthor() throws {
        let f = try Fixture()
        let author = try f.assign("Rowan")
        let verifier = try f.assign("Toni")
        for i in 0..<2 {
            let agent = try #require(f.workers.last?.turn.agent)
            _ = try f.owner.tool(.evidence(operationID: UUID(), text: "Replay case \(i) passed", outcome: .passed), agent: agent, spaces: [])
            f.owner.finish(agent, result: .success("Checked case \(i)"))
        }
        f.owner.finish(f.lead, result: .success("Reviewing"))
        guard case let .launch(first) = f.effects.withValue({ $0.last }) else { Issue.record("No review"); return }
        _ = try f.owner.tool(.review(operationID: UUID(), assignmentID: verifier.id, attemptID: verifier.attemptID,
                                     evidence: "Checked case 1", outcome: .passed), agent: first.turn.agent, spaces: [])
        f.owner.finish(first.turn.agent, result: .success("Toni's review passed"))
        guard case let .launch(reminder) = f.effects.withValue({ $0.last }) else { Issue.record("No reminder"); return }
        #expect(reminder.turn.agent != first.turn.agent)
        #expect(reminder.prompt.contains(author.attemptID.rawValue))
        #expect(!reminder.prompt.contains(verifier.attemptID.rawValue))
        let count = f.effects.withValue { $0.count }
        f.owner.finish(reminder.turn.agent, result: .success("No decision"))
        #expect(f.effects.withValue { $0.count } == count, "A missed decision must not start an endless retry loop")
        #expect(try f.read().assignments.map(\.phase) == [.reported, .verified])
    }

    @Test func reportBeyondTheOriginalByteLimitRetainsEveryScalarAndFinalFailure() throws {
        let f = try Fixture()
        let job = try f.assign("Rowan")
        let worker = try #require(f.workers.first)
        let text = String(repeating: "x", count: 16_383) + "🧪" + String(repeating: "界", count: 6_000) + "last test failed"
        f.owner.finish(f.lead, result: .success("Waiting"))
        f.owner.finish(worker.turn.agent, result: .success(text))
        let history = try f.owner.request(.history(f.id, assignmentID: job.id, before: nil))
        #expect(history.entries.filter { $0.kind == .engineer }.map(\.text).joined() == text)
        guard case let .launch(review) = f.effects.withValue({ $0.last }) else { Issue.record("No review"); return }
        #expect(review.prompt.contains("last test failed"))
        #expect(review.prompt.contains("orchestrator_report"))
    }

    @Test func reviewRetainsTheLastCheckAndCanPagePastProgressWithoutLeakingAttempts() throws {
        let f = try Fixture()
        let work = try f.assign("Rowan")
        let worker = try #require(f.workers.first?.turn.agent)
        let result = String(repeating: "detail ", count: 200) + "last case: nonadjacent replay passed"
        let evidence = String(repeating: "x", count: 15_500) + "check: 820, expected 820"
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: evidence, outcome: .passed), agent: worker, spaces: [])
        let newest = OrchestratorTool.report(assignmentID: work.id, attemptID: work.attemptID, before: nil)
        #expect(throws: OrchestrationError.self) { try f.owner.tool(newest, agent: worker, spaces: []) }
        for _ in 0..<14 {
            _ = try f.owner.tool(.progress(operationID: UUID(), text: "Checking"), agent: worker, spaces: [])
        }
        f.owner.finish(f.lead, result: .success("Waiting for evidence"))
        f.owner.finish(worker, result: .success(result))
        guard case let .launch(review) = f.effects.withValue({ $0.last }) else {
            Issue.record("Missing lead review"); return
        }
        #expect(review.prompt.contains(result))
        #expect(review.prompt.contains("orchestrator_report before"))
        let history = try f.owner.request(.history(f.id, assignmentID: work.id, before: nil))
        let cursor = try #require(history.entries.last?.id)
        #expect(review.prompt.contains(cursor.uuidString))
        let command = OrchestratorTool.report(assignmentID: work.id, attemptID: work.attemptID, before: cursor)
        let earlier = try f.owner.tool(command, agent: review.turn.agent, spaces: [])
        #expect(earlier.contains("check: 820, expected 820"))
        #expect(!earlier.contains("Checking"))
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: work.id, prompt: "Check again", model: nil),
                             agent: review.turn.agent, spaces: [f.space])
        #expect(throws: OrchestrationError.self) { try f.owner.tool(newest, agent: review.turn.agent, spaces: []) }
    }

    @Test func aFailedCheckCannotBeOutvotedAndOnlyACorrectionCanPass() throws {
        let f = try Fixture()
        let work = try f.assign("Rowan")
        let worker = try #require(f.workers.first?.turn.agent)
        for outcome in [OrchestratorAssignment.Check.passed, .failed, .passed] {
            _ = try f.owner.tool(.evidence(operationID: UUID(), text: "Replay check", outcome: outcome), agent: worker, spaces: [])
        }
        f.owner.finish(worker, result: .success("Finished the test run"))
        #expect(try f.read().assignments.first?.phase == .failed)
        #expect(throws: OrchestrationError.self) {
            try f.owner.tool(.review(operationID: UUID(), assignmentID: work.id, attemptID: work.attemptID,
                                     evidence: "One check passed", outcome: .passed), agent: f.lead, spaces: [])
        }
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: work.id, prompt: "Fix the replay", model: nil),
                             agent: f.lead, spaces: [f.space])
        let retry = try #require(f.workers.last?.turn)
        let attempt = try #require(retry.attempt)
        #expect(try f.read().assignments.first?.check == nil)
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: "0 failed", outcome: .passed), agent: retry.agent, spaces: [])
        f.owner.finish(retry.agent, result: .success("Rechecked"))
        _ = try f.owner.tool(.review(operationID: UUID(), assignmentID: work.id, attemptID: attempt,
                                    evidence: "One alert", outcome: .passed), agent: f.lead, spaces: [])
        #expect(try f.read().assignments.first?.phase == .verified)
    }

    @Test func aNegativeOrMissingReviewCannotApprovePassingEvidence() throws {
        let f = try Fixture()
        let work = try f.assign("Rowan")
        let worker = try #require(f.workers.first?.turn.agent)
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: "One alert", outcome: .passed), agent: worker, spaces: [])
        f.owner.finish(worker, result: .success("Done"))
        #expect(throws: OrchestrationError.self) {
            try f.owner.tool(.review(operationID: UUID(), assignmentID: work.id, attemptID: work.attemptID,
                                     evidence: "Unchecked"), agent: f.lead, spaces: [])
        }
        _ = try f.owner.tool(.review(operationID: UUID(), assignmentID: work.id, attemptID: work.attemptID,
                                    evidence: "Two alerts on reconnect", outcome: .failed), agent: f.lead, spaces: [])
        #expect(try f.read().assignments.first?.phase == .failed)
    }

    @Test func aCorrectionNeedsItsOwnEvidenceAndOldCallbacksCannotChangeIt() throws {
        let f = try Fixture()
        let work = try f.assign("Rowan")
        let worker = try #require(f.workers.first?.turn.agent)
        let evidence = OrchestratorTool.evidence(operationID: UUID(), text: "first test failed", outcome: .failed)
        _ = try f.owner.tool(evidence, agent: worker, spaces: [])
        f.owner.finish(worker, result: .success("Reported"))
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: work.id, prompt: "Try again", model: nil), agent: f.lead, spaces: [f.space])
        let correction = try #require(f.workers.last)
        #expect(correction.turn.session == f.workers.first?.turn.session)
        #expect(correction.turn.attempt != work.attemptID)
        f.owner.finish(worker, result: .success("outdated"))
        #expect(try f.read().assignments.first?.phase == .running)
        f.owner.finish(correction.turn.agent, result: .success("Fixed"))
        let current = try #require(correction.turn.attempt)
        for attempt in [work.attemptID, current] {
            #expect(throws: OrchestrationError.self) { try f.owner.tool(.review(operationID: UUID(), assignmentID: work.id, attemptID: attempt, evidence: "done", outcome: .passed), agent: f.lead, spaces: []) }
        }
        #expect(try f.read().assignments.first?.phase == .reported)
    }

    private func reviewLaunches(_ f: Fixture) -> [OrchestratorOwner.Launch] {
        f.effects.withValue { effects in
            effects.compactMap { if case let .launch(launch) = $0, launch.turn.reviewEvent { return launch }; return nil }
        }
    }

    @Test(arguments: ["Team", "Everything", "the team"]) func anInitiativeNamedLikeAReservedWordIsScopedNotTheWholeTeam(_ name: String) throws {
        let f = try Fixture()
        _ = try f.assign("Ada", group: name)
        _ = try f.assign("Bo", group: "Other")
        let stopped = try f.send("Stop \(name)")
        #expect(stopped.leads.first?.stopped == false)
        #expect(stopped.initiatives.map(\.stopped) == [true, false])
        #expect(stopped.assignments.last?.phase == .queued)
        f.owner.finish(try #require(f.workers.first?.turn.agent), result: .success("Interrupted"))
        let resumed = try f.send("Resume \(name)")
        #expect(resumed.initiatives.map(\.stopped) == [false, false])
        // Without such an initiative the same words still mean the whole team.
        let g = try Fixture()
        #expect(try g.send("Stop the team").leads.first?.stopped == true)
    }

    @Test func aWaitingModelDoesNotSuppressTheMissedVerdictReminderForOtherWork() throws {
        let f = try Fixture()
        let job = try f.assign("Kai")
        _ = try f.assign("Lia", model: "missing/model")
        let worker = try #require(f.workers.first?.turn.agent)
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: "Checked 170", outcome: .passed), agent: worker, spaces: [])
        f.owner.finish(worker, result: .success("Passed"))
        f.owner.finish(f.lead, result: .success("Ready"))
        let review = try #require(reviewLaunches(f).last)
        f.owner.finish(review.turn.agent, result: .success("Forgot to submit a verdict"))
        let reminders = reviewLaunches(f)
        #expect(reminders.count == 2)
        #expect(reminders.last?.prompt.contains(job.attemptID.rawValue) == true)
        let count = f.effects.withValue { $0.count }
        f.owner.finish(try #require(reminders.last).turn.agent, result: .success("Still no verdict"))
        #expect(f.effects.withValue { $0.count } == count, "The reminder is single-shot")
        #expect(try f.read().assignments.map(\.phase) == [.reported, .waiting])
    }

    @Test func aReplacementAttemptCannotReplayAnEarlierAttemptsEvidenceReceipt() throws {
        let f = try Fixture()
        let job = try f.assign("Kai")
        let first = try #require(f.workers.first?.turn.agent)
        let command = OrchestratorTool.evidence(operationID: UUID(), text: "Checked 170", outcome: .passed)
        let receipt = try f.owner.tool(command, agent: first, spaces: [])
        #expect(try f.owner.tool(command, agent: first, spaces: []) == receipt, "The same attempt may retry")
        f.owner.finish(first, result: .success("Done"))
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: job.id, prompt: "Retry", model: nil),
                             agent: f.lead, spaces: [f.space])
        let replacement = try #require(f.workers.last?.turn.agent)
        #expect(throws: OrchestrationError.self) { try f.owner.tool(command, agent: replacement, spaces: []) }
        f.owner.finish(replacement, result: .success("Done"))
        let latest = try #require(f.read().assignments.first)
        #expect(latest.check == nil)
        #expect(throws: OrchestrationError.self) {
            try f.owner.tool(.review(operationID: UUID(), assignmentID: job.id, attemptID: latest.attemptID,
                                     evidence: "I checked the result", outcome: .passed), agent: f.lead, spaces: [])
        }
        #expect(try f.read().assignments.first?.phase != .verified)
    }
}
