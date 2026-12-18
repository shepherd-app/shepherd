import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Orchestrator managed writers", .integrationTimeLimit)
struct OrchestratorIsolationTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture

    private func initialize(_ f: Fixture) throws -> URL {
        let dir = URL(fileURLWithPath: f.space.path)
        try "base".write(to: dir.appendingPathComponent("tracked"), atomically: true, encoding: .utf8)
        try git(["init", "-q", "-b", "main"], in: dir)
        try git(["add", "tracked"], in: dir)
        try git(["-c", "user.name=Fixture", "-c", "user.email=test@example.com", "commit", "-qm", "Base"], in: dir)
        return dir
    }

    private func command(_ f: Fixture, _ name: String = "Quill", readOnly: Bool? = nil) -> OrchestratorTool {
        .assign(operationID: UUID(), engineer: name, expertise: "Editing", initiative: nil, spaceID: f.space.id,
                title: name, prompt: "Edit", model: nil, readOnly: readOnly, isolated: true)
    }

    private func prepare(_ f: Fixture) throws -> OrchestratorOwner.Launch {
        let launch = try #require(f.workers.last)
        let plan = try #require(launch.isolation)
        return try f.owner.pin(plan.prepare(), for: launch)
    }

    @Test func serverRunsThreeActualWritersAndStopsWithoutDiscardingTheirWork() async throws {
        try StubPi.installAsEngine()
        let repo = try makeScratchRepo(files: ["tracked": "base"])
        defer { try? FileManager.default.removeItem(at: repo) }
        let remote = try RemoteHost(orchestrators: true); defer { remote.stop() }
        remote.host.useRealPeerCheck()
        let viewer = try await remote.typed(); defer { viewer.disconnect() }
        let space = Space(name: "Atlas", path: repo.path)
        try await remote.server.addSpace(space)
        let lead = OrchestratorID()
        _ = try await viewer.orchestrators(.message(lead, operationID: UUID(), expectedRevision: 0,
                                                    text: "fixture-delegate:parallel:\(space.id.rawValue)"))
        try await eventually("one live shared writer and two isolated writers", timeout: .seconds(20)) {
            let state = try await viewer.orchestrators(.read(lead))
            if let problem = state.assignments.first(where: { $0.phase == .failed }) {
                let entries = try await viewer.orchestrators(.history(lead, assignmentID: problem.id, before: nil)).entries
                throw OrchestrationError(entries.map(\.text).joined(separator: "\n"))
            }
            return state.assignments.map(\.phase) == [.running, .running, .running, .queued]
                && state.assignments.prefix(3).allSatisfy { job in
                    (try? String(contentsOfFile: (job.worktree?.path ?? repo.path) + "/tracked", encoding: .utf8)) == job.title
                }
        }
        let running = try await viewer.orchestrators(.read(lead))
        let checkouts = running.assignments.compactMap(\.worktree)
        #expect(checkouts.count == 2 && Set(checkouts.map(\.branch)).count == 2)
        #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("escaped").path))
        _ = try await viewer.orchestrators(.stop(lead, operationID: UUID(), expectedRevision: try #require(running.leads.first?.revision), initiativeID: nil))
        try await eventually("all three writers exit and the queued one never starts", timeout: .seconds(20)) {
            try await viewer.orchestrators(.read(lead)).assignments.allSatisfy { $0.phase == .stopped }
        }
        for job in running.assignments.prefix(3) {
            #expect(try String(contentsOfFile: (job.worktree?.path ?? repo.path) + "/tracked", encoding: .utf8) == job.title)
        }
    }

    @Test func twoIsolatedWritersAndOneSharedWriterPreserveDirtyFilesAndCorrections() throws {
        let f = try Fixture()
        let repo = try initialize(f)
        let file = repo.appendingPathComponent("tracked")
        try "staged".write(to: file, atomically: true, encoding: .utf8)
        try git(["add", "tracked"], in: repo)
        try "dirty".write(to: file, atomically: true, encoding: .utf8)
        try "private".write(to: repo.appendingPathComponent("extra"), atomically: true, encoding: .utf8)
        try f.assign("Shared")
        let assign = command(f)
        let receipt = try f.owner.tool(assign, agent: f.lead, spaces: [f.space])
        #expect(try f.owner.tool(assign, agent: f.lead, spaces: [f.space]) == receipt)
        let first = try prepare(f)
        let work = try #require(first.turn.assignment)
        let path = URL(fileURLWithPath: first.turn.folder)
        let firstFile = path.appendingPathComponent("tracked")
        #expect(try String(contentsOf: firstFile, encoding: .utf8) == "base")
        #expect(!FileManager.default.fileExists(atPath: path.appendingPathComponent("extra").path))
        try "isolated".write(to: firstFile, atomically: true, encoding: .utf8)
        try "new".write(to: path.appendingPathComponent("extra"), atomically: true, encoding: .utf8)
        _ = try f.owner.tool(command(f, "Mira"), agent: f.lead, spaces: [f.space])
        let second = try prepare(f)
        #expect(Set(f.workers.map(\.turn.folder)).count == 3)
        // Explicitly shared: without that choice, a writer here would get its own worktree instead of waiting.
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: "Queued", expertise: "Editing", initiative: nil, spaceID: f.space.id,
                                     title: "Queued", prompt: "Edit", model: nil, isolated: false), agent: f.lead, spaces: [f.space])
        #expect(try f.read().assignments.last?.phase == .queued)
        #expect(try f.read().assignments.map(\.phase) == [.running, .running, .running, .queued])
        #expect(try String(contentsOfFile: second.turn.folder + "/tracked", encoding: .utf8) == "base")
        let review = try #require(first.isolation).review()
        #expect(review.summary.contains("Possible conflicts with the Space on 2 path"))
        f.owner.finish(first.turn.agent, result: .success("Edited"), isolationReview: review)
        let job = try #require(f.read().assignments.first { $0.id == work })
        #expect(job.worktree?.review?.contains(review.summary) == true)
        try "other".write(toFile: second.turn.folder + "/tracked", atomically: true, encoding: .utf8)
        f.owner.finish(second.turn.agent, result: .success("Edited"), isolationReview: try #require(second.isolation).review())
        let sibling = try #require(f.read().assignments.first { $0.id == second.turn.assignment })
        #expect(sibling.worktree?.review?.contains("Possible conflicts with 1 other isolated report") == true)
        #expect(try job.worktree?.base == git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .newlines))
        #expect(try git(["branch", "--show-current"], in: path) == (job.worktree?.branch ?? "") + "\n")
        #expect(try git(["show", ":tracked"], in: repo) == "staged")
        #expect(try String(contentsOf: file, encoding: .utf8) == "dirty")
        #expect(try String(contentsOf: repo.appendingPathComponent("extra"), encoding: .utf8) == "private")
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: work, prompt: "Fix", model: nil),
                             agent: f.lead, spaces: [f.space])
        let again = try prepare(f)
        #expect(again.turn.folder == first.turn.folder && again.turn.attempt != first.turn.attempt)
        _ = try f.send("Stop")
        f.owner.finish(again.turn.agent, result: .success("Late"))
        #expect(try f.read().assignments.first { $0.id == work }?.phase == .stopped)
        #expect(try String(contentsOf: firstFile, encoding: .utf8) == "isolated")
        #expect(try GitWorktree.containsCheckout(repo: repo.path, checkout: path.path))
    }

    @Test func rejectsConflictingModesAndNonGitAndNeverAdoptsAReplacedCheckout() throws {
        let f = try Fixture()
        #expect(throws: OrchestrationError.self) { try f.owner.tool(command(f), agent: f.lead, spaces: [f.space]) }
        _ = try initialize(f)
        #expect(throws: OrchestrationError.self) { try f.owner.tool(command(f, readOnly: true), agent: f.lead, spaces: [f.space]) }
        _ = try f.owner.tool(command(f), agent: f.lead, spaces: [f.space])
        let first = try prepare(f)
        let retained = first.turn.folder + "-retained"
        try FileManager.default.moveItem(atPath: first.turn.folder, toPath: retained)
        try FileManager.default.createSymbolicLink(atPath: first.turn.folder, withDestinationPath: f.space.path)
        let isolation = try #require(first.isolation)
        #expect(throws: OrchestrationError.self) { try isolation.prepare() }
        #expect(throws: OrchestrationError.self) { try first.openDirectory() }
        #expect(try String(contentsOfFile: retained + "/tracked", encoding: .utf8) == "base")
    }

    @Test func aStopDuringPreparationRejectsTheLateCheckoutAndKeepsItsBranch() throws {
        let f = try Fixture()
        let repo = try initialize(f)
        _ = try f.owner.tool(command(f), agent: f.lead, spaces: [f.space])
        let launch = try #require(f.workers.first)
        let prepared = try #require(launch.isolation).prepare()
        _ = try f.send("Stop")
        #expect(throws: OrchestrationError.self) { try f.owner.pin(prepared, for: launch) }
        f.owner.finish(launch.turn.agent, result: .failure(OrchestratorTurnFailure.stopped))
        let job = try #require(f.read().assignments.first)
        #expect(job.phase == .stopped && job.worktree?.path == prepared.worktree.path)
        #expect(try GitWorktree.containsCheckout(repo: repo.path, checkout: prepared.worktree.path))
    }

    @Test func anUnknownIsolatedWriterReservesOnlyItsManagedFolderAcrossRestart() throws {
        let f = try Fixture()
        _ = try initialize(f)
        _ = try f.owner.tool(command(f), agent: f.lead, spaces: [f.space])
        let worker = try prepare(f)
        let next = OrchestratorWriterExclusionTests.Restarted(f)
        let state = try next.owner.request(.read(f.id))
        let job = try #require(state.assignments.first)
        #expect(job.phase == .unknown && job.worktree?.path == worker.turn.folder)
        let shared = try next.assign("Shared", in: f.space)
        #expect(try next.owner.request(.read(shared)).assignments.map(\.phase) == [.running])
        let alias = try next.assign("Other", in: Space(name: "Alias", path: worker.turn.folder))
        #expect(try next.owner.request(.read(alias)).assignments.map(\.phase) == [.queued])
        #expect(next.workers.count == 1)
    }
}
