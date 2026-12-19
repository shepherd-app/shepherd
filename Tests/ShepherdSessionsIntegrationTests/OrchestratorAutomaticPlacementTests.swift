import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// The safety of automatic placement: what makes a Space eligible is read on the owner's queue, so it must stay bounded
/// and never follow a link or leave the repository; a plan never takes an occupied folder or branch; one dispatch can
/// place several writers; and the recorded choice, base and checkout survive an older store, a restart and a correction.
/// The store, reservations and Git are real; only the processes are stand-ins (`Fixture`). Nothing here runs `prepare()`'s
/// sandboxed Git.
@Suite("Orchestrator automatic placement safety", .integrationTimeLimit)
struct OrchestratorAutomaticPlacementTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture
    typealias Restarted = OrchestratorWriterExclusionTests.Restarted
    let scratch = ScratchDirectories()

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
    private func commit(_ dir: URL) throws -> String {
        try Data("base".utf8).write(to: dir.appendingPathComponent("tracked"))
        try git(["init", "-q", "-b", "main"], in: dir)
        try git(["add", "tracked"], in: dir)
        try git(["commit", "-qm", "Base"], in: dir)
        return try git(["rev-parse", "HEAD"], in: dir).trimmingCharacters(in: .newlines)
    }

    private func assign(_ f: Fixture, _ name: String, in space: Space, isolated: Bool? = nil, model: String? = nil) throws {
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Editing", initiative: nil, spaceID: space.id,
                                     title: name, prompt: "Edit", model: model, isolated: isolated),
                             agent: f.lead, spaces: [space])
    }

    private func job(_ f: Fixture, _ name: String) throws -> OrchestratorAssignment {
        try #require(try f.read().assignments.first { $0.title == name })
    }

    private func launch(_ f: Fixture, _ name: String) throws -> OrchestratorOwner.Launch {
        let id = try job(f, name).id
        return try #require(f.workers.last { $0.turn.assignment == id })
    }

    // MARK: Eligibility reads

    @Test func eligibilityReadsOnlySmallRegularFilesInsideTheRepository() throws {
        let root = try scratch.make("eligible")
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
        try commit(repo)
        let admin = repo.appendingPathComponent(".git")
        let head = admin.appendingPathComponent("HEAD")
        #expect(OrchestratorIsolation.committedHead(repo.path))

        func withHead(_ text: String, _ check: () throws -> Void) throws {
            try Data(text.utf8).write(to: head)
            try check()
            try Data("ref: refs/heads/main\n".utf8).write(to: head)
        }
        // Ref names that leave refs/heads, or that Git itself would refuse.
        for escape in ["ref: refs/heads/../../config", "ref: refs/heads/../HEAD", "ref: refs/remotes/origin/main",
                       "ref: refs/heads/.hidden", "ref: refs/heads/a b", "ref: refs/heads/main.lock", "ref: refs/heads//main",
                       "ref: /etc/passwd", "ref: refs/heads/main\nref: refs/heads/other", String(repeating: "a", count: 41)] {
            try withHead(escape) { #expect(!OrchestratorIsolation.committedHead(repo.path), "\(escape)") }
        }
        // An oversized HEAD is not read.
        try withHead("ref: refs/heads/main" + String(repeating: " ", count: 5000)) { #expect(!OrchestratorIsolation.committedHead(repo.path)) }

        // A FIFO in place of HEAD is refused at once, without waiting for a writer.
        try FileManager.default.removeItem(at: head)
        try #require(mkfifo(head.path, 0o600) == 0)
        let start = ContinuousClock.now
        #expect(!OrchestratorIsolation.committedHead(repo.path))
        #expect(ContinuousClock.now - start < .seconds(1))
        try FileManager.default.removeItem(at: head)
        try Data("ref: refs/heads/main\n".utf8).write(to: head)
        #expect(OrchestratorIsolation.committedHead(repo.path))

        // A loose ref that is a link, or reached through a linked folder, is never followed, even to a real commit.
        let sha = try git(["rev-parse", "HEAD"], in: repo).trimmingCharacters(in: .newlines)
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside.appendingPathComponent("heads"), withIntermediateDirectories: true)
        try Data((sha + "\n").utf8).write(to: outside.appendingPathComponent("heads/side"))
        try FileManager.default.createSymbolicLink(atPath: admin.appendingPathComponent("refs/heads/linked").path,
                                                   withDestinationPath: outside.appendingPathComponent("heads/side").path)
        try withHead("ref: refs/heads/linked") { #expect(!OrchestratorIsolation.committedHead(repo.path)) }
        try FileManager.default.createSymbolicLink(atPath: admin.appendingPathComponent("refs/heads/through").path,
                                                   withDestinationPath: outside.appendingPathComponent("heads").path)
        try withHead("ref: refs/heads/through/side") { #expect(!OrchestratorIsolation.committedHead(repo.path)) }

        // Packed refs: an exact line counts; an oversized file is not read.
        try git(["pack-refs", "--all"], in: repo)
        #expect(!FileManager.default.fileExists(atPath: admin.appendingPathComponent("refs/heads/main").path))
        #expect(OrchestratorIsolation.committedHead(repo.path))
        let packed = admin.appendingPathComponent("packed-refs")
        let original = try Data(contentsOf: packed)
        try (original + Data(repeating: UInt8(ascii: "#"), count: OrchestratorIsolation.packedRefsLimit)).write(to: packed)
        #expect(!OrchestratorIsolation.committedHead(repo.path))
        try original.write(to: packed)
        try withHead("ref: refs/heads/mai") { #expect(!OrchestratorIsolation.committedHead(repo.path)) }

        // A linked worktree (a .git file) is its own root; a symlinked .git is not.
        let linked = root.appendingPathComponent("linked")
        try git(["worktree", "add", "-q", "-b", "other", linked.path], in: repo)
        #expect(OrchestratorIsolation.committedHead(linked.path))
        let alias = root.appendingPathComponent("alias")
        try FileManager.default.createDirectory(at: alias, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: alias.appendingPathComponent(".git").path, withDestinationPath: admin.path)
        #expect(!OrchestratorIsolation.committedHead(alias.path))
        // A gitdir file that names a FIFO is refused too.
        let odd = root.appendingPathComponent("odd")
        try FileManager.default.createDirectory(at: odd, withIntermediateDirectories: false)
        try #require(mkfifo(odd.appendingPathComponent(".git").path, 0o600) == 0)
        #expect(!OrchestratorIsolation.committedHead(odd.path))
    }

    @Test func aPlanNeverTakesAnOccupiedFolderBranchOrRegistration() throws {
        let root = try scratch.make("occupied")
        let repo = root.appendingPathComponent("repo"), storage = root.appendingPathComponent("storage")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
        try commit(repo)
        let admin = repo.appendingPathComponent(".git").path
        for occupy in ["folder", "link", "branch", "registration"] {
            let work = AssignmentID()
            let plan = try #require(OrchestratorIsolation.automatic(source: repo.path, assignment: work, directory: storage))
            let path = plan.worktree.path, branch = plan.worktree.branch
            switch occupy {
            case "folder": try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            case "link":
                try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: repo.path)
            case "branch": try git(["branch", branch], in: repo)
            default: try FileManager.default.createDirectory(atPath: admin + "/worktrees/" + branch, withIntermediateDirectories: true)
            }
            #expect(OrchestratorIsolation.automatic(source: repo.path, assignment: work, directory: storage) == nil, "\(occupy)")
        }
        // Team storage inside the Space, or the Space inside team storage, is never planned.
        #expect(OrchestratorIsolation.automatic(source: repo.path, assignment: AssignmentID(), directory: repo.appendingPathComponent("x")) == nil)
        #expect(OrchestratorIsolation.automatic(source: repo.path, assignment: AssignmentID(), directory: root) == nil)
    }

    // MARK: Dispatch

    /// The lead's direct edit holds three automatic writers; when it completes, one dispatch places the first in the shared
    /// checkout and gives the other two their own worktrees, in a single committed revision. An exact model pin is kept.
    @Test func oneDispatchPlacesASharedWriterAndTwoDistinctWorktreesAfterADirectEdit() throws {
        let f = try Fixture()
        let folder = try scratch.make("direct")
        try commit(folder)
        let space = Space(name: "Repo", path: folder.path)
        let call = OrchestratorDirect(agent: f.lead, operation: UUID(), spaceID: space.id, action: .write(path: "new", content: "x"))
        _ = try f.owner.reserveDirect(call, spaces: [space], home: PiSetup.app.files)
        try assign(f, "A", in: space)
        try assign(f, "B", in: space)
        try assign(f, "C", in: space, model: "stub/model-b")
        for name in ["A", "B", "C"] {
            let held = try job(f, name)
            #expect(held.phase == .queued && held.isolated == nil, "\(name)")
            let blockers = try #require(try f.read().schedule?.first { $0.id == held.id }).blockers
            #expect(blockers.last == "Queued for the shared checkout: the lead is editing this Space directly.", "\(name)")
        }
        #expect(f.workers.isEmpty)
        let before = try #require(try f.read().leads.first?.revision)

        #expect(throws: CancellationError.self) { try f.owner.completeDirect(call) { throw CancellationError() } }
        #expect(try f.read().leads.first?.revision == before + 1, "placement and launch were committed together")
        let a = try launch(f, "A"), b = try launch(f, "B"), c = try launch(f, "C")
        #expect(f.workers.count == 3)
        #expect(a.turn.folder == folder.path && a.isolation == nil && a.keys.contains("path:" + PiHome.canonical(folder.path)))
        let plans = [try #require(b.isolation), try #require(c.isolation)]
        #expect(Set(plans.map(\.worktree.path)).count == 2 && Set(plans.map(\.worktree.branch)).count == 2)
        #expect(b.turn.folder == plans[0].worktree.path && c.turn.folder == plans[1].worktree.path)
        #expect(c.turn.model == "stub/model-b", "an exact pin moves with the work")
        for (name, plan) in zip(["B", "C"], plans) {
            let placed = try job(f, name)
            #expect(placed.isolated == true && placed.worktree?.path == plan.worktree.path && placed.worktree?.base == nil)
        }
        #expect(!b.keys.contains { $0.hasPrefix("space:") } && !c.keys.contains { $0.hasPrefix("space:") })
    }

    /// Stop leaves unplaced work unplaced; after Resume, a correction is placed once it can start.
    @Test func stoppedWorkIsNeverPlacedAndIsPlacedWhenCorrectedLater() throws {
        let f = try Fixture()
        try commit(URL(fileURLWithPath: f.space.path))
        try assign(f, "Waiting", in: f.space, model: "stub/absent-model")
        try assign(f, "Holder", in: f.space)
        #expect(try job(f, "Waiting").phase == .waiting)
        _ = try f.send("Stop")
        #expect(try job(f, "Waiting").phase == .stopped && job(f, "Waiting").isolated == nil && job(f, "Waiting").worktree == nil)
        #expect(try job(f, "Holder").phase == .stopping)
        f.owner.finish(try launch(f, "Holder").turn.agent, result: .failure(OrchestratorTurnFailure.stopped))
        f.owner.finish(f.lead, result: .success("Stopped"))
        #expect(f.workers.count == 1)
        #expect(try f.read().assignments.allSatisfy { $0.isolated == nil })

        _ = try f.send("Resume")
        _ = try f.send("Continue")
        let lead = try #require(f.effects.withValue { $0.compactMap { if case let .launch(l) = $0, l.space == nil { return l }; return nil } }.last)
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: "Holder two", expertise: "Editing", initiative: nil, spaceID: f.space.id,
                                     title: "Holder two", prompt: "Edit", model: nil, isolated: false),
                             agent: lead.turn.agent, spaces: [f.space])
        #expect(try job(f, "Holder two").phase == .running)
        _ = try f.owner.tool(.followUp(operationID: UUID(), assignmentID: try job(f, "Waiting").id, prompt: "Again", model: "stub/model-a"),
                             agent: lead.turn.agent, spaces: [f.space])
        let placed = try launch(f, "Waiting")
        #expect(placed.isolation != nil && placed.turn.folder != f.space.path && placed.turn.model == "stub/model-a")
    }

    // MARK: Persistence

    /// A store written before automatic placement has no record of it: those writers keep the shared checkout forever.
    @Test func anOlderStoreKeepsItsWritersInTheSharedCheckout() throws {
        let f = try Fixture()
        try commit(URL(fileURLWithPath: f.space.path))
        try assign(f, "Old", in: f.space)
        f.owner.finish(try launch(f, "Old").turn.agent, result: .success("Done"))
        let old = try job(f, "Old")

        // Rewrite the stored state as an older host wrote it: no automaticCheckouts key at all.
        let store = try OrchestratorStore(directory: f.root.appendingPathComponent("orchestrators"))
        let stored = try #require(try store.load(f.id))
        var state = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
        #expect(state["automaticCheckouts"] != nil)
        state["automaticCheckouts"] = nil
        var summary = try #require(state["summary"] as? [String: Any])
        let revision = try #require(summary["revision"] as? Int)
        summary["revision"] = revision + 1
        state["summary"] = summary
        let data = try JSONSerialization.data(withJSONObject: state)
        try store.save(summary: try JSONDecoder().decode(OrchestratorSummary.self, from: JSONSerialization.data(withJSONObject: summary)),
                       expectedRevision: revision, state: data, entries: [])

        let next = Restarted(f)
        _ = try next.assign("Holder", in: f.space)
        let current = try #require(try next.owner.request(.read(f.id)).leads.first?.revision)
        _ = try next.owner.request(.message(f.id, operationID: UUID(), expectedRevision: current, text: "Continue"))
        let lead = try #require(next.launches.last { $0.space == nil && $0.team == f.id })
        _ = try next.owner.tool(.followUp(operationID: UUID(), assignmentID: old.id, prompt: "Again", model: nil),
                                agent: lead.turn.agent, spaces: [f.space])
        let waiting = try #require(try next.owner.request(.read(f.id)).assignments.first { $0.id == old.id })
        #expect(waiting.phase == .queued && waiting.isolated == nil && waiting.worktree == nil)
        let blockers = try #require(try next.owner.request(.read(f.id)).schedule?.first { $0.id == old.id }).blockers
        #expect(blockers.count == 1 && blockers[0].hasPrefix("Waiting for another team's writer"))
        #expect(next.workers.count == 1)
    }

    /// The commit Git started from is stored before the engineer can start, and kept across a restart and a correction.
    /// `prepare()` (sandboxed Git) is replaced by what it records: the created folder's keys and the base.
    @Test func theBaseIsCommittedBeforeLaunchAndKeptAcrossRestartAndCorrection() throws {
        let f = try Fixture()
        let head = try commit(URL(fileURLWithPath: f.space.path))
        try assign(f, "Shared", in: f.space)
        try assign(f, "Placed", in: f.space)
        let planned = try launch(f, "Placed")
        let path = try #require(planned.isolation).worktree.path
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let isolation = try #require(planned.isolation)
        var plan = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(isolation)) as? [String: Any])
        plan["keys"] = OrchestratorOwner.writerKeys(path)
        var worktree = try #require(plan["worktree"] as? [String: Any])
        worktree["base"] = head
        plan["worktree"] = worktree
        let prepared = try JSONDecoder().decode(OrchestratorIsolation.self, from: JSONSerialization.data(withJSONObject: plan))

        let start = ContinuousClock.now
        let pinned = try f.owner.pin(prepared, for: planned)
        let elapsed = ContinuousClock.now - start
        // Another owner over the same store sees the base as soon as pin returns, before the runtime may start the engineer.
        let observer = Restarted(f)
        let stored = try #require(try observer.owner.request(.read(f.id)).assignments.first { $0.title == "Placed" })
        #expect(stored.worktree?.base == head && pinned.isolation?.worktree.base == head)
        #expect(pinned.keys == OrchestratorOwner.writerKeys(path))
        print("pin committed base \(head.prefix(12)) in \(elapsed) (owner store, before start)")

        // After that restart (the writer is unknown) and a confirmed exit, the correction reuses checkout and base.
        observer.owner.confirmedExit(stored.id, marker: planned.marker)
        let revision = try #require(try observer.owner.request(.read(f.id)).leads.first?.revision)
        _ = try observer.owner.request(.message(f.id, operationID: UUID(), expectedRevision: revision, text: "Continue"))
        let lead = try #require(observer.launches.last { $0.space == nil && $0.team == f.id })
        _ = try observer.owner.tool(.followUp(operationID: UUID(), assignmentID: stored.id, prompt: "Fix", model: nil),
                                    agent: lead.turn.agent, spaces: [f.space])
        let again = try #require(observer.workers.last)
        #expect(again.turn.assignment == stored.id && again.turn.folder == path)
        #expect(again.isolation?.worktree.base == head && again.isolation?.keys == OrchestratorOwner.writerKeys(path))
    }

    /// A Space replaced after its worktree was planned is refused before Git runs, so the plan can't reach another folder.
    @Test func aStalePlanIsRefusedWhenItsSpaceIsReplaced() throws {
        let f = try Fixture()
        try commit(URL(fileURLWithPath: f.space.path))
        try assign(f, "Shared", in: f.space)
        try assign(f, "Placed", in: f.space)
        let plan = try #require(try launch(f, "Placed").isolation)
        let moved = f.root.appendingPathComponent("Moved")
        try FileManager.default.moveItem(atPath: f.space.path, toPath: moved.path)
        try FileManager.default.createDirectory(atPath: f.space.path, withIntermediateDirectories: false)
        try commit(URL(fileURLWithPath: f.space.path))
        #expect(throws: OrchestrationError.self) { try plan.prepare() }
        try FileManager.default.removeItem(atPath: f.space.path)
        try FileManager.default.createSymbolicLink(atPath: f.space.path, withDestinationPath: moved.path)
        #expect(throws: OrchestrationError.self) { try plan.prepare() }
        #expect(!FileManager.default.fileExists(atPath: plan.worktree.path))
    }
}
