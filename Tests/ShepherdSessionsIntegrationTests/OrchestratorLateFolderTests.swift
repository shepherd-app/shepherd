import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A writer's folder can be reserved before it exists (an isolated checkout is created by Git after
/// dispatch) and be named differently once it does ("/var/…" and "/private/var/…"). The reservation must
/// cover every spelling, the folder and its subfolders, from dispatch through Stop, restart and the one exit
/// that releases it, using the owner's real SQLite store.
@Suite("Orchestrator late-created writer folders", .integrationTimeLimit)
struct OrchestratorLateFolderTests {
    typealias Fixture = OrchestratorOwnerTests.Fixture
    typealias Restarted = OrchestratorWriterExclusionTests.Restarted

    /// A lead on a new team of `owner` assigns `name` to `space`.
    private func assign(_ name: String, in space: Space, owner: OrchestratorOwner,
                        launches: () -> [OrchestratorOwner.Launch]) throws -> OrchestratorID {
        let team = OrchestratorID()
        _ = try owner.request(.message(team, operationID: UUID(), expectedRevision: 0, text: "Investigate \(name)"))
        let lead = try #require(launches().last { $0.space == nil && $0.team == team })
        _ = try owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Delivery", initiative: nil,
                                   spaceID: space.id, title: "Edit \(name)", prompt: "Edit", model: nil),
                           agent: lead.turn.agent, spaces: [space])
        return team
    }

    private func launches(_ f: Fixture) -> [OrchestratorOwner.Launch] {
        f.effects.withValue { $0.compactMap { if case let .launch(launch) = $0 { return launch }; return nil } }
    }

    private func phases(_ team: OrchestratorID, _ owner: OrchestratorOwner) throws -> [OrchestratorAssignment.Phase] {
        try owner.request(.read(team)).assignments.map(\.phase)
    }

    private func folder(_ f: Fixture, _ name: String) throws -> Space {
        let url = f.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return Space(name: name, path: url.path)
    }

    @Test func aCheckoutCreatedBeforePinStaysHeldThroughStopRestartAndExactlyOneRelease() throws {
        let f = try Fixture()
        let repo = URL(fileURLWithPath: f.space.path)
        try "base".write(to: repo.appendingPathComponent("tracked"), atomically: true, encoding: .utf8)
        _ = try git(["init", "-q", "-b", "main"], in: repo)
        _ = try git(["add", "tracked"], in: repo)
        _ = try git(["-c", "user.name=Fixture", "-c", "user.email=test@example.com", "commit", "-qm", "Base"], in: repo)
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: "Quill", expertise: "Editing", initiative: nil, spaceID: f.space.id,
                                     title: "Quill", prompt: "Edit", model: nil, isolated: true),
                             agent: f.lead, spaces: [f.space])
        let launch = try #require(f.workers.first)
        let work = try #require(launch.turn.assignment)
        let path = launch.turn.folder
        #expect(!FileManager.default.fileExists(atPath: path), "reserved before the checkout exists")
        #expect(launch.keys == ["path:\(path)"])

        // The actual mkdir: Git creates the checkout, as the runtime does before pinning it.
        let prepared = try #require(launch.isolation).prepare()
        #expect(FileManager.default.fileExists(atPath: path))
        let spelled = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        try #require(spelled != path, "the scratch root must be reached through /private (TMPDIR) to give the folder two spellings")
        #expect(OrchestratorOwner.writerKeys(path).first == launch.keys.first, "the same name before and after mkdir")
        #expect(OrchestratorOwner.writerKeys(spelled) == OrchestratorOwner.writerKeys(path))
        let inside = URL(fileURLWithPath: spelled).appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: false)
        let checkout = Space(name: "Checkout", path: spelled), nested = Space(name: "Inside", path: inside.path)
        let elsewhere = try folder(f, "Elsewhere")

        // Before pin, a writer in the checkout under its other spelling, or inside it, waits; an unrelated folder runs.
        let first = try assign("Kai", in: checkout, owner: f.owner) { launches(f) }
        let second = try assign("Rue", in: nested, owner: f.owner) { launches(f) }
        let free = try assign("Mira", in: elsewhere, owner: f.owner) { launches(f) }
        #expect(try phases(first, f.owner) == [.queued] && phases(second, f.owner) == [.queued])
        #expect(try phases(free, f.owner) == [.running])
        #expect(f.workers.map(\.team) == [f.id, free])
        f.owner.finish(try #require(f.workers.last).turn.agent, result: .success("Done"))

        // Stop: the writer is stopping until its process exits. The late checkout is refused and the folder stays held.
        _ = try f.send("Stop")
        #expect(throws: OrchestrationError.self) { try f.owner.pin(prepared, for: launch) }
        #expect(try f.read().assignments.map(\.phase) == [.stopping])
        #expect(try phases(first, f.owner) == [.queued] && phases(second, f.owner) == [.queued])
        #expect(f.workers.count == 2)

        // Restart before the exit is confirmed: unknown, and still held under every spelling and inside.
        let next = Restarted(f)
        #expect(try phases(f.id, next.owner) == [.unknown])
        let again = try next.assign("Lee", in: checkout), canonical = try next.assign("Ash", in: Space(name: "Exact", path: path))
        let deeper = try next.assign("Bo", in: nested)
        let other = try next.assign("Noor", in: elsewhere)
        for team in [again, canonical, deeper] { #expect(try phases(team, next.owner) == [.queued]) }
        #expect(next.workers.map(\.team) == [other], "only the unrelated folder runs")
        next.owner.finish(try #require(next.workers.first).turn.agent, result: .success("Done"))

        // Only this writer's own marker releases it, and only once.
        next.owner.confirmedExit(work, marker: UUID())
        #expect(next.workers.count == 1)
        next.owner.confirmedExit(work, marker: launch.marker)
        let job = try #require(try next.owner.request(.read(f.id)).assignments.first)
        #expect(job.phase == .stopped && job.detail == "Writer exited; result unknown")
        let started = next.workers.dropFirst()
        #expect(started.count == 1, "the waiting writers overlap one another, so exactly one takes the checkout")
        next.owner.confirmedExit(work, marker: launch.marker)
        #expect(next.workers.count == 2)
        let exits = try next.owner.request(.read(f.id)).entries.filter { $0.text == "The interrupted writer exited. No result was assumed." }
        #expect(exits.count == 1)
    }

    /// The same race without Git's worktree command (which `prepare()` runs under `sandbox-exec`, so a sandboxed runner can't):
    /// the managed folder is created with a plain mkdir after dispatch and before pin, and pinned with the keys `prepare()`
    /// would record. Then Stop until exit, an unknown restart and exactly one release, over the owner's SQLite store.
    @Test func aFolderMadeBeforePinIsHeldUnderEverySpellingThroughPinStopRestartAndOneRelease() throws {
        let f = try Fixture()
        let repo = URL(fileURLWithPath: f.space.path)
        try Data("base".utf8).write(to: repo.appendingPathComponent("tracked"))
        for arguments in [["init", "-q", "-b", "main"], ["add", "tracked"],
                          ["-c", "user.name=Fixture", "-c", "user.email=test@example.com", "commit", "-qm", "Base"]] {
            // Output to /dev/null and no atomic writes: this test needs no system temporary folder.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = arguments
            process.currentDirectoryURL = repo
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0, "git \(arguments[0])")
        }
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: "Quill", expertise: "Editing", initiative: nil, spaceID: f.space.id,
                                     title: "Quill", prompt: "Edit", model: nil, isolated: true),
                             agent: f.lead, spaces: [f.space])
        let launch = try #require(f.workers.first)
        let work = try #require(launch.turn.assignment)
        let path = launch.turn.folder
        #expect(!FileManager.default.fileExists(atPath: path) && launch.keys == ["path:\(path)"], "reserved before the folder exists")

        // The actual mkdir, before pin.
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        let spelled = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        try #require(spelled != path, "the scratch root must be reached through /private (TMPDIR) to give the folder two spellings")
        let inside = URL(fileURLWithPath: spelled).appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: false)
        let checkout = Space(name: "Checkout", path: spelled), nested = Space(name: "Inside", path: inside.path)
        let elsewhere = try folder(f, "Elsewhere")
        let first = try assign("Kai", in: checkout, owner: f.owner) { launches(f) }
        let second = try assign("Rue", in: nested, owner: f.owner) { launches(f) }
        let free = try assign("Mira", in: elsewhere, owner: f.owner) { launches(f) }
        #expect(try phases(first, f.owner) == [.queued] && phases(second, f.owner) == [.queued])
        #expect(try phases(free, f.owner) == [.running])
        #expect(f.workers.map(\.team) == [f.id, free])
        f.owner.finish(try #require(f.workers.last).turn.agent, result: .success("Done"))

        // Pin with the keys preparation records once the folder exists: it now also has a node.
        let isolation = try #require(launch.isolation)
        var plan = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(isolation)) as? [String: Any])
        let keys = OrchestratorOwner.writerKeys(path)
        #expect(keys.count == 2 && keys.first == launch.keys.first, "the same path key before and after mkdir")
        plan["keys"] = keys
        var worktree = try #require(plan["worktree"] as? [String: Any])
        worktree["base"] = String(repeating: "a", count: 40)
        plan["worktree"] = worktree
        let prepared = try JSONDecoder().decode(OrchestratorIsolation.self, from: JSONSerialization.data(withJSONObject: plan))
        let pinned = try f.owner.pin(prepared, for: launch)
        #expect(pinned.keys == keys)
        #expect(try phases(first, f.owner) == [.queued] && phases(second, f.owner) == [.queued])
        #expect(f.workers.count == 2)

        // Stop: stopping until the process exits, still held.
        _ = try f.send("Stop")
        #expect(try f.read().assignments.map(\.phase) == [.stopping])
        #expect(try phases(first, f.owner) == [.queued] && phases(second, f.owner) == [.queued])
        #expect(f.workers.count == 2)

        // Restart before the exit is confirmed.
        let next = Restarted(f)
        #expect(try phases(f.id, next.owner) == [.unknown])
        let held = try [next.assign("Lee", in: checkout), next.assign("Ash", in: Space(name: "Exact", path: path)),
                        next.assign("Bo", in: nested), next.assign("Cy", in: Space(name: "Under", path: path + "/Sources"))]
        let other = try next.assign("Noor", in: elsewhere)
        for team in held { #expect(try phases(team, next.owner) == [.queued]) }
        #expect(next.workers.map(\.team) == [other], "only the unrelated folder runs")
        next.owner.finish(try #require(next.workers.first).turn.agent, result: .success("Done"))

        // Only this writer's own marker releases it, and only once.
        next.owner.confirmedExit(work, marker: UUID())
        #expect(next.workers.count == 1)
        #expect(try phases(f.id, next.owner) == [.unknown])
        next.owner.confirmedExit(work, marker: launch.marker)
        let job = try #require(try next.owner.request(.read(f.id)).assignments.first)
        #expect(job.phase == .stopped && job.detail == "Writer exited; result unknown")
        #expect(next.workers.count == 2, "the waiting writers overlap one another, so exactly one takes the folder")
        next.owner.confirmedExit(work, marker: launch.marker)
        #expect(next.workers.count == 2)
        let exits = try next.owner.request(.read(f.id)).entries.filter { $0.text == "The interrupted writer exited. No result was assumed." }
        #expect(exits.count == 1)
    }

    /// Stored isolation keys match today's keys only for the same folder: an older host's "/var/…" spelling is
    /// accepted, while a replaced or renamed folder, a redirected symlink or a symlink put in its place is not.
    @Test func sameFolderAcceptsOnlyTheLegacySpellingOfTheSameInode() throws {
        let f = try Fixture()
        let path = PiHome.canonical(try folder(f, "Checkout").path)
        let spelled = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        try #require(spelled != path, "the scratch root must be reached through /private (TMPDIR) to give the folder two spellings")
        let stored = OrchestratorOwner.writerKeys(path)
        let legacy = ["path:\(spelled)"] + stored.dropFirst()
        #expect(OrchestratorOwner.sameFolder(stored, OrchestratorOwner.writerKeys(path)))
        #expect(OrchestratorOwner.sameFolder(legacy, OrchestratorOwner.writerKeys(path)), "an older host's spelling of the same inode")
        #expect(!OrchestratorOwner.sameFolder(nil, OrchestratorOwner.writerKeys(path)))
        #expect(!OrchestratorOwner.sameFolder([stored[0]], OrchestratorOwner.writerKeys(path)), "a path without its node")

        // Renamed away, and a new folder at the same path.
        let manager = FileManager.default
        try manager.moveItem(atPath: path, toPath: path + "-moved")
        #expect(!OrchestratorOwner.sameFolder(stored, OrchestratorOwner.writerKeys(path + "-moved")))
        try manager.createDirectory(atPath: path, withIntermediateDirectories: false)
        #expect(!OrchestratorOwner.sameFolder(stored, OrchestratorOwner.writerKeys(path)))
        #expect(!OrchestratorOwner.sameFolder(legacy, OrchestratorOwner.writerKeys(path)))

        // A symlink put in the folder's place, pointing at the moved original or elsewhere.
        try manager.removeItem(atPath: path)
        try manager.createSymbolicLink(atPath: path, withDestinationPath: path + "-moved")
        #expect(!OrchestratorOwner.sameFolder(stored, OrchestratorOwner.writerKeys(path)))
        #expect(!OrchestratorOwner.sameFolder(legacy, OrchestratorOwner.writerKeys(path)))
        // A restored reservation keeps its own path, in either spelling, but never takes the link target's node.
        #expect(OrchestratorOwner.restoredKeys([stored[0]]) == [stored[0]])
        #expect(OrchestratorOwner.restoredKeys(["path:\(spelled)"]) == ["path:\(spelled)", stored[0]])

        // A Space reached through a symlink that is later redirected.
        let a = try folder(f, "A").path, b = try folder(f, "B").path, link = f.root.appendingPathComponent("Link").path
        try manager.createSymbolicLink(atPath: link, withDestinationPath: a)
        let through = OrchestratorOwner.writerKeys(link)
        #expect(OrchestratorOwner.sameFolder(through, OrchestratorOwner.writerKeys(link)))
        try manager.removeItem(atPath: link)
        try manager.createSymbolicLink(atPath: link, withDestinationPath: b)
        #expect(!OrchestratorOwner.sameFolder(through, OrchestratorOwner.writerKeys(link)))
    }

    /// An older host stored the "/var/…" spelling of an existing folder. After an upgrade and restart, a writer
    /// in a subfolder spelled "/private/var/…" still waits, while a sibling with a shared name prefix runs.
    @Test func aReservationStoredWithAnOlderSpellingHoldsNestedFoldersAfterRestart() throws {
        let f = try Fixture()
        let work = try f.assign("Rowan").id
        let canonical = PiHome.canonical(f.space.path)
        let spelled = URL(fileURLWithPath: canonical).resolvingSymlinksInPath().path
        try #require(spelled != canonical, "the scratch root must be reached through /private (TMPDIR) to give the folder two spellings")
        let db = try OrchestratorStore(directory: f.root.appendingPathComponent("orchestrators"))
        var team = try JSONDecoder().decode(OrchestratorTeam.self, from: #require(try db.load(f.id)))
        let keys = try #require(team.writerFolders?[work.rawValue])
        #expect(keys.first == "path:\(canonical)")
        team.writerFolders?[work.rawValue] = ["path:\(spelled)"] + keys.dropFirst()
        let revision = team.summary.revision
        team.summary.revision += 1
        try db.save(summary: team.summary, expectedRevision: revision, state: JSONEncoder().encode(team), entries: [])

        let inner = try folder(f, "Atlas/Sources"), sibling = try folder(f, "Atlas2")
        let next = Restarted(f)
        let held = try next.assign("Kai", in: Space(name: "Inner", path: PiHome.canonical(inner.path)))
        let free = try next.assign("Mira", in: sibling)
        #expect(try phases(held, next.owner) == [.queued])
        #expect(next.workers.map(\.team) == [free])
        next.owner.confirmedExit(work, marker: try #require(f.workers.first).marker)
        #expect(next.workers.map(\.team) == [free, held])
    }
}
