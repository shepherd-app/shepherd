import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A writer assigned without an explicit checkout choice: the first one to start takes the shared checkout; another that
/// would only wait for a live writer gets the existing managed worktree at committed HEAD, where the Space supports one.
/// Explicit choices, readers, earlier attempts' checkouts and every hold are kept. The store, reservations and Git are real;
/// only the processes are stand-ins (`Fixture`).
@Suite("Orchestrator automatic checkouts", .integrationTimeLimit)
struct OrchestratorAutomaticCheckoutTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture
    typealias Restarted = OrchestratorWriterExclusionTests.Restarted

    /// Git with its output in a file beside the repository, not the system temporary folder, which a sandboxed runner can't write.
    @discardableResult
    private func git(_ arguments: [String], in dir: URL) throws -> String {
        let output = dir.deletingLastPathComponent().appendingPathComponent(".git-output-\(UUID().uuidString)")
        try Data().write(to: output)
        defer { try? FileManager.default.removeItem(at: output) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-c", "user.name=Fixture", "-c", "user.email=test@example.com"] + arguments
        process.currentDirectoryURL = dir
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = try FileHandle(forWritingTo: output)
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0, "git \(arguments.joined(separator: " "))")
        return try String(contentsOf: output, encoding: .utf8)
    }

    @discardableResult
    private func commit(_ dir: URL, _ content: String = "base") throws -> String {
        try Data(content.utf8).write(to: dir.appendingPathComponent("tracked"))
        _ = try git(["init", "-q", "-b", "main"], in: dir)
        _ = try git(["add", "tracked"], in: dir)
        _ = try git(["commit", "-qm", "Base"], in: dir)
        return try git(["rev-parse", "HEAD"], in: dir).trimmingCharacters(in: .newlines)
    }

    private func assign(_ f: Fixture, _ name: String, in space: Space? = nil, readOnly: Bool? = nil, isolated: Bool? = nil,
                        model: String? = nil, schedule: OrchestratorScheduleOptions? = nil) throws -> OrchestratorAssignment {
        let space = space ?? f.space
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Editing", initiative: nil, spaceID: space.id,
                                     title: name, prompt: "Edit", model: model, readOnly: readOnly, isolated: isolated, schedule: schedule),
                             agent: f.lead, spaces: [f.space, space])
        return try job(f, name)
    }

    private func job(_ f: Fixture, _ name: String) throws -> OrchestratorAssignment {
        try #require(try f.read().assignments.first { $0.title == name })
    }

    private func launch(_ f: Fixture, _ name: String) throws -> OrchestratorOwner.Launch {
        let id = try job(f, name).id
        return try #require(f.workers.last { $0.turn.assignment == id })
    }

    private func blockers(_ f: Fixture, _ name: String) throws -> [String] {
        let id = try job(f, name).id
        return try #require(try f.read().schedule?.first { $0.id == id }).blockers
    }

    /// The placement itself, before Git runs: which checkout each writer gets, what the lead, the engineer and the
    /// person see, and that later attempts keep it.
    @Test func theFirstWriterSharesAndASecondIsPlacedInAWorktreeThatLaterAttemptsKeep() throws {
        let f = try Fixture()
        let repo = URL(fileURLWithPath: f.space.path)
        try commit(repo)
        try Data("dirty".utf8).write(to: repo.appendingPathComponent("tracked"))

        let shared = try assign(f, "Shared")
        #expect(shared.phase == .running && shared.isolated == nil && shared.worktree == nil && shared.detail == "Working")
        let first = try launch(f, "Shared")
        #expect(first.turn.folder == f.space.path && first.isolation == nil)

        let second = try assign(f, "Second")
        #expect(second.phase == .running && second.isolated == true && second.detail == "Working in an isolated worktree")
        let isolated = try launch(f, "Second")
        let plan = try #require(isolated.isolation)
        #expect(isolated.turn.folder == plan.worktree.path && isolated.turn.folder != f.space.path)
        #expect(isolated.keys == ["path:\(plan.worktree.path)"], "reserved before the checkout exists, never the shared Space")
        #expect(second.worktree?.path == plan.worktree.path && second.worktree?.base == nil, "the base is recorded when Git creates it")
        #expect(isolated.prompt.contains("The host chose this worktree because another writer holds the shared checkout"))
        let history = try f.owner.request(.history(f.id, assignmentID: second.id, before: nil)).entries
        #expect(history.contains { $0.kind == .progress && $0.text.hasPrefix("Automatic checkout:") && $0.text.contains(plan.worktree.path)
            && $0.text.contains("Uncommitted changes in the Space") && $0.text.contains("Nothing is integrated") })
        #expect(try String(contentsOf: repo.appendingPathComponent("tracked"), encoding: .utf8) == "dirty")
        #expect(!FileManager.default.fileExists(atPath: plan.worktree.path), "only the runtime's Git preparation creates it")

        // A correction goes back to the same worktree.
        f.owner.finish(isolated.turn.agent, result: .success("Edited"))
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: second.id, prompt: "Fix", model: nil), agent: f.lead, spaces: [f.space])
        let again = try launch(f, "Second")
        #expect(again.turn.folder == plan.worktree.path && again.turn.attempt != isolated.turn.attempt && again.isolation != nil)
        f.owner.finish(again.turn.agent, result: .success("Fixed"))

        // The writer that took the shared checkout keeps it too: with another writer there, its correction waits.
        f.owner.finish(first.turn.agent, result: .success("Edited"))
        let holder = try assign(f, "Holder", isolated: false)
        #expect(holder.phase == .running && holder.worktree == nil)
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: shared.id, prompt: "Fix", model: nil), agent: f.lead, spaces: [f.space])
        let waiting = try job(f, "Shared")
        #expect(waiting.phase == .queued && waiting.isolated == nil && waiting.worktree == nil)
        #expect(waiting.detail == "Waiting for Holder to finish writing in this folder. One writer at a time; read-only work is not held.")
        #expect(try blockers(f, "Shared").count == 1, "a settled shared checkout explains nothing about isolation")
        #expect(f.workers.count == 4)
    }

    /// The real Git preparation (`prepare()` runs Git under sandbox-exec, as the runtime does): committed HEAD only, and the
    /// Space's staged, unstaged and untracked changes stay where they are.
    @Test func theWorktreeStartsAtCommittedHeadAndTheDirtySpaceIsLeftAlone() throws {
        let f = try Fixture()
        let repo = URL(fileURLWithPath: f.space.path)
        let head = try commit(repo)
        try Data("staged".utf8).write(to: repo.appendingPathComponent("tracked"))
        try git(["add", "tracked"], in: repo)
        try Data("dirty".utf8).write(to: repo.appendingPathComponent("tracked"))
        try Data("untracked".utf8).write(to: repo.appendingPathComponent("extra"))
        _ = try assign(f, "Shared")
        let second = try assign(f, "Second")
        let isolated = try launch(f, "Second")
        let ready = try f.owner.pin(try #require(isolated.isolation).prepare(), for: isolated)
        let checkout = URL(fileURLWithPath: ready.turn.folder)
        #expect(try String(contentsOf: checkout.appendingPathComponent("tracked"), encoding: .utf8) == "base")
        #expect(!FileManager.default.fileExists(atPath: checkout.appendingPathComponent("extra").path))
        #expect(try job(f, "Second").worktree?.base == head)
        #expect(try String(contentsOf: repo.appendingPathComponent("tracked"), encoding: .utf8) == "dirty")
        #expect(try git(["show", ":tracked"], in: repo) == "staged")
        #expect(try String(contentsOf: repo.appendingPathComponent("extra"), encoding: .utf8) == "untracked")
        #expect(try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .newlines) == head)

        try Data("isolated".utf8).write(to: checkout.appendingPathComponent("tracked"))
        f.owner.finish(ready.turn.agent, result: .success("Edited"), isolationReview: try #require(ready.isolation).review())
        let reviewed = try job(f, "Second")
        #expect(reviewed.phase == .reported && reviewed.worktree?.review?.contains("changed path") == true)
        let notes = try f.owner.request(.history(f.id, assignmentID: second.id, before: nil)).entries
        #expect(notes.contains { $0.text.contains("Nothing was integrated") && $0.text.contains("Base \(head)") })
        #expect(try GitWorktree.containsCheckout(repo: repo.path, checkout: ready.turn.folder), "nothing removed the worktree")
        #expect(try String(contentsOf: checkout.appendingPathComponent("tracked"), encoding: .utf8) == "isolated")
    }

    @Test func explicitChoicesReadersAndHeldWorkNeverTakeAWorktree() throws {
        let f = try Fixture()
        _ = try commit(URL(fileURLWithPath: f.space.path))
        let holder = try assign(f, "Holder")
        #expect(holder.phase == .running && holder.isolated == nil)

        let shared = try assign(f, "Pinned shared", isolated: false)
        #expect(shared.phase == .queued && shared.worktree == nil)
        #expect(try blockers(f, "Pinned shared") == [shared.detail], "an explicit shared choice just queues")

        let reader = try assign(f, "Reader", readOnly: true)
        #expect(reader.phase == .running && reader.isolated == nil && reader.worktree == nil)
        #expect(try launch(f, "Reader").turn.folder == f.space.path)

        let dependent = try assign(f, "Dependent", schedule: .init(dependencies: [holder.id]))
        #expect(dependent.phase == .waiting && dependent.isolated == nil)
        let paused = try assign(f, "Paused", schedule: .init(paused: true))
        #expect(paused.phase == .waiting && paused.detail == "Paused before dispatch." && paused.isolated == nil)
        let pinned = try assign(f, "Pinned model", model: "stub/absent-model")
        #expect(pinned.phase == .waiting && pinned.isolated == nil)
        for name in ["Dependent", "Paused", "Pinned model"] {
            // Placed only once nothing else holds it; until then the schedule lists what does, and nothing about checkouts.
            #expect(try !blockers(f, name).contains { $0.hasPrefix("Queued for the shared checkout") }, "\(name)")
        }

        let chosen = try assign(f, "Chosen", isolated: true)
        #expect(chosen.phase == .running && chosen.isolated == true)
        #expect(f.workers.count == 3, "holder, reader and the explicit worktree")

        // When the holder finishes, the explicit shared writer takes the checkout; held work still waits, unplaced.
        f.owner.finish(try launch(f, "Holder").turn.agent, result: .success("Done"))
        #expect(try job(f, "Pinned shared").phase == .running)
        for name in ["Dependent", "Paused", "Pinned model"] { #expect(try job(f, name).phase == .waiting && job(f, name).isolated == nil) }
        _ = try f.send("Stop")
        #expect(try f.read().assignments.filter { $0.isolated == true }.map(\.title) == ["Chosen"])
        #expect(f.workers.count == 4)
    }

    /// Work that depends on other work may need that work's uncommitted edits, which a worktree from HEAD lacks.
    @Test func dependentWorkStaysWithTheSharedCheckoutWhenItBecomesEligible() throws {
        let f = try Fixture()
        _ = try commit(URL(fileURLWithPath: f.space.path))
        let first = try assign(f, "First")
        let agent = try launch(f, "First").turn.agent
        _ = try f.owner.tool(.evidence(operationID: UUID(), text: "Replay check: one alert.", outcome: .passed), agent: agent, spaces: [])
        f.owner.finish(agent, result: .success("Done"))
        let reported = try job(f, "First")
        _ = try f.owner.tool(.review(operationID: UUID(), assignmentID: first.id, attemptID: reported.attemptID, evidence: "Checked the alert.",
                                     outcome: .passed), agent: f.lead, spaces: [])
        #expect(try job(f, "First").phase == .verified)
        #expect(try assign(f, "Holder", isolated: false).phase == .running)
        let dependent = try assign(f, "Dependent", schedule: .init(dependencies: [first.id]))
        #expect(dependent.phase == .queued && dependent.isolated == nil && dependent.worktree == nil)
        #expect(try blockers(f, "Dependent").last
                == "Queued for the shared checkout: it depends on other work, and a worktree would not include that work's uncommitted edits.")
        f.owner.finish(try launch(f, "Holder").turn.agent, result: .success("Done"))
        #expect(try launch(f, "Dependent").turn.folder == f.space.path && job(f, "Dependent").isolated == nil)
    }

    @Test func nonGitSubfolderAndUncommittedSpacesQueueWithTheReason() throws {
        let f = try Fixture()
        // Not a Git checkout.
        #expect(try assign(f, "Outer").phase == .running)
        let plain = try assign(f, "Plain")
        #expect(plain.phase == .queued && plain.isolated == nil)
        #expect(plain.detail == "Waiting for Outer to finish writing in this folder. One writer at a time; read-only work is not held.")
        #expect(try blockers(f, "Plain") == [plain.detail, "Queued for the shared checkout: " + OrchestratorOwner.unsupportedIsolation])
        f.owner.finish(try launch(f, "Outer").turn.agent, result: .success("Done"))
        #expect(try job(f, "Plain").phase == .running && job(f, "Plain").isolated == nil)
        f.owner.finish(try launch(f, "Plain").turn.agent, result: .success("Done"))

        // A Space inside a checkout is never widened to the whole repository.
        let repo = URL(fileURLWithPath: f.space.path)
        _ = try commit(repo)
        let inner = repo.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: inner, withIntermediateDirectories: false)
        let subfolder = Space(name: "Sources", path: inner.path)
        #expect(try assign(f, "Root").phase == .running)
        let nested = try assign(f, "Nested", in: subfolder)
        #expect(nested.phase == .queued && nested.isolated == nil && nested.worktree == nil)
        #expect(try blockers(f, "Nested").last == "Queued for the shared checkout: " + OrchestratorOwner.unsupportedIsolation)
        #expect(f.workers.count == 3)

        // Committed HEAD only: an unborn branch has none.
        let scratch = f.root.appendingPathComponent("Unborn")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        _ = try git(["init", "-q", "-b", "main"], in: scratch)
        #expect(!OrchestratorIsolation.committedHead(scratch.path))
        let unborn = Space(name: "Unborn", path: scratch.path)
        #expect(try assign(f, "Unborn first", in: unborn).phase == .running)
        #expect(try assign(f, "Unborn second", in: unborn).phase == .queued)
        #expect(try job(f, "Unborn second").isolated == nil)
        #expect(OrchestratorIsolation.committedHead(repo.path))
        #expect(!OrchestratorIsolation.committedHead(inner.path))
        _ = try git(["pack-refs", "--all"], in: repo)
        #expect(OrchestratorIsolation.committedHead(repo.path), "a packed branch still names its commit")
        _ = try git(["checkout", "-q", "--detach"], in: repo)
        #expect(OrchestratorIsolation.committedHead(repo.path), "a detached HEAD names its commit")
    }

    @Test func theChosenCheckoutIsCommittedBeforeLaunchAndSurvivesRestartAndFollowUp() throws {
        let f = try Fixture()
        _ = try commit(URL(fileURLWithPath: f.space.path))
        let holder = try assign(f, "Holder")
        let second = try assign(f, "Second")
        let planned = try launch(f, "Second")
        let path = try #require(planned.isolation).worktree.path
        #expect(second.isolated == true)

        // Restart before Git ran: both outcomes are unknown and the choice is what was stored with the launch.
        let next = Restarted(f)
        let state = try next.owner.request(.read(f.id))
        let stored = try #require(state.assignments.first { $0.id == second.id })
        #expect(stored.phase == .unknown && stored.isolated == true && stored.worktree?.path == path)
        #expect(try #require(state.assignments.first { $0.id == holder.id }).isolated == nil)

        // An automatic writer in another team waits for the unknown shared writer, and doesn't isolate around it.
        let other = try next.assign("Other", in: f.space)
        let waiting = try #require(try next.owner.request(.read(other)).assignments.first)
        #expect(waiting.phase == .queued && waiting.detail == "Waiting for earlier writer to stop" && waiting.isolated == nil)
        #expect(try next.owner.request(.read(other)).schedule?.first?.blockers.last
                == "Queued for the shared checkout: an earlier writer's exit is unconfirmed, so no worktree is chosen around it.")
        #expect(next.workers.isEmpty)

        // Once its exit is confirmed, a correction goes back to the same worktree.
        next.owner.confirmedExit(second.id, marker: planned.marker)
        let revision = try #require(try next.owner.request(.read(f.id)).leads.first?.revision)
        _ = try next.owner.request(.message(f.id, operationID: UUID(), expectedRevision: revision, text: "Continue"))
        let lead = try #require(next.launches.last { $0.space == nil && $0.team == f.id })
        _ = try next.owner.tool(.followUp(operationID: UUID(), assignmentID: second.id, prompt: "Continue", model: nil),
                                agent: lead.turn.agent, spaces: [f.space])
        let resumed = try #require(next.workers.last)
        #expect(resumed.turn.assignment == second.id && resumed.turn.folder == path && resumed.isolation != nil)
    }

    @Test func anAutomaticWriterNotYetPlacedIsPlacedOnItsFirstEligibleAttemptAfterRestart() throws {
        let f = try Fixture()
        _ = try commit(URL(fileURLWithPath: f.space.path))
        // Waiting for a pinned model that this Mac lacks: never eligible, so never placed.
        let paused = try assign(f, "Paused", model: "stub/absent-model")
        #expect(paused.phase == .waiting && paused.isolated == nil)
        let next = Restarted(f)
        let held = try #require(try next.owner.request(.read(f.id)).assignments.first)
        #expect(held.phase == .stopped && held.detail == "Held after restart" && held.isolated == nil)

        // Another team's live writer holds the checkout; the correction is the first eligible attempt.
        _ = try next.assign("Holder", in: f.space)
        #expect(next.workers.count == 1 && next.workers[0].isolation == nil)
        let revision = try #require(try next.owner.request(.read(f.id)).leads.first?.revision)
        _ = try next.owner.request(.message(f.id, operationID: UUID(), expectedRevision: revision, text: "Continue"))
        let lead = try #require(next.launches.last { $0.space == nil && $0.team == f.id })
        _ = try next.owner.tool(.followUp(operationID: UUID(), assignmentID: paused.id, prompt: "Continue", model: "stub/model-a"),
                                agent: lead.turn.agent, spaces: [f.space])
        let placed = try #require(next.workers.last)
        #expect(placed.turn.assignment == paused.id && placed.isolation != nil && placed.turn.folder != f.space.path)
    }
}
