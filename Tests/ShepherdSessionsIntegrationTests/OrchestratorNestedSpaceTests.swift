import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// Spaces can nest: a repository and one of its subfolders are both Spaces. A writer in either edits
/// files the other can reach, so only one of them runs; readers and sibling folders are not held.
@Suite("Orchestrator nested Spaces", .integrationTimeLimit)
struct OrchestratorNestedSpaceTests {
    let scratch = ScratchDirectories()
    typealias Fixture = OrchestratorOwnerTests.Fixture
    typealias Restarted = OrchestratorWriterExclusionTests.Restarted

    private func space(_ f: Fixture, _ relative: String) throws -> Space {
        let url = URL(fileURLWithPath: f.space.path).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return Space(name: relative, path: url.path)
    }

    private func assign(_ f: Fixture, _ name: String, in space: Space, readOnly: Bool? = nil) throws {
        _ = try f.owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Editing", initiative: nil, spaceID: space.id,
                                     title: "Work for \(name)", prompt: "Edit", model: nil, readOnly: readOnly),
                             agent: f.lead, spaces: [space])
    }

    private func job(_ f: Fixture, _ name: String) throws -> OrchestratorAssignment {
        try #require(try f.read().assignments.first { $0.title == "Work for \(name)" })
    }

    private func agent(_ f: Fixture, _ name: String) throws -> AgentID {
        let id = try job(f, name).id
        return try #require(f.workers.last { $0.turn.assignment == id }).turn.agent
    }

    @Test func aWriterInAParentOrChildSpaceWaitsButReadersAndSiblingsDoNot() throws {
        let f = try Fixture()
        let inner = try space(f, "Sources/App"), sibling = try space(f, "Sources/AppKit"), other = try space(f, "Docs")
        try assign(f, "Outer", in: f.space)
        try assign(f, "Inner", in: inner)
        try assign(f, "Reader", in: inner, readOnly: true)
        #expect(try job(f, "Outer").phase == .running)
        let held = try job(f, "Inner")
        #expect(held.phase == .queued)
        #expect(held.detail == "Waiting for Outer to finish writing in this folder. One writer at a time; read-only work is not held.")
        #expect(try job(f, "Reader").phase == .running)
        #expect(f.workers.count == 2)

        f.owner.finish(try agent(f, "Outer"), result: .success("Wrote"))
        #expect(try job(f, "Inner").phase == .running)
        // Now the child holds the tree: a new parent writer waits, a sibling whose name merely shares a prefix runs.
        try assign(f, "Outer Again", in: f.space)
        try assign(f, "Sibling", in: sibling)
        try assign(f, "Elsewhere", in: other)
        #expect(try job(f, "Outer Again").phase == .queued)
        #expect(try job(f, "Sibling").phase == .running, "Sources/AppKit is not inside Sources/App")
        #expect(try job(f, "Elsewhere").phase == .running)
        let parent = try job(f, "Outer Again").detail
        #expect(parent.hasPrefix("Waiting for Inner"), "\(parent)")

        for name in ["Inner", "Sibling", "Elsewhere"] { f.owner.finish(try agent(f, name), result: .success("Wrote")) }
        #expect(try job(f, "Outer Again").phase == .running)
    }

    @Test func anUnknownWriterInAParentSpaceHoldsAChildSpaceAcrossRestart() throws {
        let f = try Fixture()
        let inner = try space(f, "Sources")
        try assign(f, "Outer", in: f.space)
        let next = Restarted(f)
        #expect(try next.owner.request(.read(f.id)).assignments.map(\.phase) == [.unknown])
        let team = try next.assign("Inner", in: inner)
        let held = try #require(try next.owner.request(.read(team)).assignments.first)
        #expect(held.phase == .queued && held.detail == "Waiting for earlier writer to stop")
        #expect(next.workers.isEmpty)
    }

    /// The same folder through the Data volume's own spelling ("/System/Volumes/Data/Users/…" for "/Users/…").
    /// realpath keeps that spelling, so only the folder's identity shows the nesting.
    /// Only a folder on the system disk has it (`ScratchDisk.system`).
    private func dataVolumeSpelling(of space: Space) throws -> Space {
        let path = "/System/Volumes/Data" + PiHome.canonical(space.path)
        var alias = stat(), original = stat()
        try #require(stat(path, &alias) == 0 && stat(space.path, &original) == 0)
        try #require(alias.st_dev == original.st_dev && alias.st_ino == original.st_ino)
        try #require(PiHome.canonical(path) != PiHome.canonical(space.path), "the alias must remain a different spelling")
        return Space(name: space.name + " (Data)", path: path)
    }

    @Test func nestingIsFoundThroughTheDataVolumeSpellingInBothDirections() throws {
        let f = try Fixture(on: .system)
        let inner = try space(f, "Sources")
        let outerAlias = try dataVolumeSpelling(of: f.space), innerAlias = try dataVolumeSpelling(of: inner)
        try assign(f, "Outer", in: outerAlias)
        try assign(f, "Inner", in: inner)
        #expect(try job(f, "Outer").phase == .running)
        #expect(try job(f, "Inner").phase == .queued)
        #expect(try job(f, "Inner").detail.hasPrefix("Waiting for Outer"))
        f.owner.finish(try agent(f, "Outer"), result: .success("Wrote"))
        #expect(try job(f, "Inner").phase == .running)
        try assign(f, "Outer Again", in: f.space)
        #expect(try job(f, "Outer Again").phase == .queued, "a child spelled normally holds its parent")
        f.owner.finish(try agent(f, "Inner"), result: .success("Wrote"))
        #expect(try job(f, "Outer Again").phase == .running)
        // The reverse spelling: a child named through the Data volume while the parent runs.
        try assign(f, "Inner Again", in: innerAlias)
        #expect(try job(f, "Inner Again").phase == .queued)
    }

    @Test func aDataVolumeSpelledParentStillHoldsItsChildAfterRestart() throws {
        let f = try Fixture(on: .system)
        let inner = try space(f, "Sources")
        try assign(f, "Outer", in: try dataVolumeSpelling(of: f.space))
        let next = Restarted(f)
        let team = try next.assign("Inner", in: inner)
        let held = try #require(try next.owner.request(.read(team)).assignments.first)
        #expect(held.phase == .queued && held.detail == "Waiting for earlier writer to stop")
        #expect(next.workers.isEmpty)
    }

    @Test func aReleasedChildLaunchesExactlyOnceThroughLaterWakeups() throws {
        let f = try Fixture()
        let inner = try space(f, "Sources"), other = try space(f, "Docs")
        try assign(f, "Outer", in: f.space)
        try assign(f, "Inner", in: inner)
        try assign(f, "Elsewhere", in: other)   // inside the parent too: it waits as well
        #expect(try job(f, "Elsewhere").phase == .queued)
        f.owner.finish(try agent(f, "Outer"), result: .success("Wrote"))
        f.owner.setModels(ScratchServer.standInModels)
        f.owner.setModels(ScratchServer.standInModels)
        let id = try job(f, "Inner").id
        #expect(f.workers.filter { $0.turn.assignment == id }.count == 1)
        #expect(try job(f, "Elsewhere").phase == .running, "siblings under a released parent run together")
        f.owner.finish(try agent(f, "Elsewhere"), result: .success("Wrote"))
        f.owner.setModels(ScratchServer.standInModels)
        #expect(f.workers.filter { $0.turn.assignment == id }.count == 1, "no relaunch of a delivered turn")
        #expect(f.workers.count == 3)
    }

    @Test func directLeadEditsAndEngineerWritersExcludeEachOtherAcrossNesting() throws {
        let f = try Fixture()
        // Direct work refuses a Space inside the team's own storage, so this tree lives elsewhere.
        let root = try scratch.make("direct", on: .system)
        let outer = Space(name: "Outer", path: root.path)
        let innerURL = root.appendingPathComponent("Sources")
        try FileManager.default.createDirectory(at: innerURL, withIntermediateDirectories: false)
        let inner = Space(name: "Sources", path: innerURL.path)
        let home = PiSetup.app.files
        func direct() -> OrchestratorDirect {
            OrchestratorDirect(agent: f.lead, operation: UUID(), spaceID: outer.id, action: .write(path: "new", content: "x"))
        }
        // Positive control: with nothing running, the parent can be reserved and released.
        let probe = direct()
        _ = try f.owner.reserveDirect(probe, spaces: [outer], home: home)
        #expect(throws: CancellationError.self) { try f.owner.completeDirect(probe) { throw CancellationError() } }

        // An engineer in the child, named through the Data volume, holds the parent against a direct edit.
        try assign(f, "Inner", in: try dataVolumeSpelling(of: inner))
        #expect(try job(f, "Inner").phase == .running)
        do {
            _ = try f.owner.reserveDirect(direct(), spaces: [outer], home: home)
            Issue.record("A direct edit took a parent whose child is being written")
        } catch let error as OrchestrationError {
            #expect(error.description == "A writer already holds this Space. Wait for it to finish.")
        }
        f.owner.finish(try agent(f, "Inner"), result: .success("Wrote"))

        // A direct edit in the parent holds a child writer until it completes, then the writer launches once.
        let call = direct()
        _ = try f.owner.reserveDirect(call, spaces: [outer], home: home)
        try assign(f, "Inner Again", in: inner)
        #expect(try job(f, "Inner Again").phase == .queued)
        #expect(f.workers.count == 1)
        #expect(throws: CancellationError.self) { try f.owner.completeDirect(call) { throw CancellationError() } }
        let id = try job(f, "Inner Again").id
        #expect(f.workers.filter { $0.turn.assignment == id }.count == 1)
        #expect(try job(f, "Inner Again").phase == .running)
    }

    private func phase(_ team: OrchestratorID, _ owner: OrchestratorOwner) throws -> OrchestratorAssignment? {
        try owner.request(.read(team)).assignments.first
    }

    @Test func aLegacyChildReservationWithoutAncestryHoldsADataSpelledParentAfterRestart() throws {
        let f = try Fixture(on: .system)
        let inner = try space(f, "Sources"), sibling = try space(f, "Docs")
        try assign(f, "Inner", in: inner)
        let work = try job(f, "Inner").id, marker = try #require(f.workers.first).marker
        // An older host stored only the folder's path and node.
        let db = try OrchestratorStore(directory: f.root.appendingPathComponent("orchestrators"))
        var team = try JSONDecoder().decode(OrchestratorTeam.self, from: #require(try db.load(f.id)))
        let stored = try #require(team.writerFolders?[work.rawValue])
        #expect(stored.contains { $0.hasPrefix(OrchestratorOwner.within) }, "this host records ancestry")
        let legacy = stored.filter { $0.hasPrefix("path:") || $0.hasPrefix("node:") || $0.hasPrefix("space:") }
        #expect(legacy.count == 3)
        team.writerFolders?[work.rawValue] = legacy
        let revision = team.summary.revision
        team.summary.revision += 1
        try db.save(summary: team.summary, expectedRevision: revision, state: JSONEncoder().encode(team), entries: [])

        let next = Restarted(f)
        let parent = try next.assign("Outer", in: try dataVolumeSpelling(of: f.space))
        let free = try next.assign("Docs", in: sibling)
        let held = try #require(try phase(parent, next.owner))
        #expect(held.phase == .queued && held.detail == "Waiting for earlier writer to stop")
        #expect(next.workers.map(\.team) == [free], "only the unrelated sibling runs")
        next.owner.finish(try #require(next.workers.first).turn.agent, result: .success("Done"))
        next.owner.confirmedExit(work, marker: UUID())
        #expect(try phase(parent, next.owner)?.phase == .queued, "another marker never releases it")
        next.owner.confirmedExit(work, marker: marker)
        next.owner.confirmedExit(work, marker: marker)
        #expect(next.workers.map(\.team) == [free, parent], "released once, the parent starts once")
    }

    @Test func aPlannedCheckoutMadeBeforePinHoldsItsDataSpellingAndFoldersInside() throws {
        let f = try Fixture(on: .system)
        let repo = URL(fileURLWithPath: f.space.path)
        try Data("base".utf8).write(to: repo.appendingPathComponent("tracked"))
        for arguments in [["init", "-q", "-b", "main"], ["add", "tracked"],
                          ["-c", "user.name=Fixture", "-c", "user.email=test@example.com", "commit", "-qm", "Base"]] {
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
        try #require(!FileManager.default.fileExists(atPath: path), "planned before the checkout exists")

        // mkdir after dispatch, before pin; then name the checkout and a folder inside it through the Data volume.
        try FileManager.default.createDirectory(atPath: path + "/Sources", withIntermediateDirectories: true)
        let beside = path + "-beside"
        try FileManager.default.createDirectory(atPath: beside, withIntermediateDirectories: false)
        let same = try dataVolumeSpelling(of: Space(name: "Checkout", path: path))
        let inside = try dataVolumeSpelling(of: Space(name: "Inside", path: path + "/Sources"))
        func lead(_ name: String, _ space: Space) throws -> OrchestratorID {
            let team = OrchestratorID()
            _ = try f.owner.request(.message(team, operationID: UUID(), expectedRevision: 0, text: "Investigate \(name)"))
            let agent = try #require(f.effects.withValue { $0.compactMap { effect -> OrchestratorOwner.Launch? in
                if case let .launch(launch) = effect, launch.space == nil, launch.team == team { return launch }; return nil } }.last).turn.agent
            _ = try f.owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Editing", initiative: nil, spaceID: space.id,
                                         title: name, prompt: "Edit", model: nil), agent: agent, spaces: [space])
            return team
        }
        let first = try lead("Kai", same), second = try lead("Rue", inside)
        let free = try lead("Mira", Space(name: "Beside", path: beside))
        #expect(try phase(first, f.owner)?.phase == .queued && phase(second, f.owner)?.phase == .queued)
        #expect(f.workers.map(\.team) == [f.id, free], "a folder beside the checkout, sharing its name prefix, runs")
        f.owner.finish(try #require(f.workers.last).turn.agent, result: .success("Done"))

        // Restart before any exit: still held through the Data volume, now with the folder's own node.
        let next = Restarted(f)
        let again = try next.assign("Lee", in: same), deeper = try next.assign("Bo", in: inside)
        for team in [again, deeper] { #expect(try phase(team, next.owner)?.phase == .queued) }
        #expect(next.workers.isEmpty)
        next.owner.confirmedExit(work, marker: launch.marker)
        #expect(next.workers.count == 1, "the two waiting writers overlap, so exactly one starts")
        next.owner.confirmedExit(work, marker: launch.marker)
        #expect(next.workers.count == 1)
    }

    @Test func releasingOneChildKeepsItsSiblingsHoldOnTheParent() throws {
        let f = try Fixture()
        let a = try space(f, "A"), b = try space(f, "B")
        try assign(f, "Alder", in: a)
        try assign(f, "Birch", in: b)
        try assign(f, "Outer", in: f.space)
        #expect(try job(f, "Alder").phase == .running && job(f, "Birch").phase == .running)
        #expect(try job(f, "Outer").phase == .queued)
        f.owner.finish(try agent(f, "Alder"), result: .success("Wrote"))
        let held = try job(f, "Outer")
        #expect(held.phase == .queued)
        #expect(held.detail == "Waiting for Birch to finish writing in this folder. One writer at a time; read-only work is not held.")
        f.owner.finish(try agent(f, "Birch"), result: .success("Wrote"))
        f.owner.setModels(ScratchServer.standInModels)
        let id = try job(f, "Outer").id
        #expect(f.workers.filter { $0.turn.assignment == id }.count == 1)
        #expect(f.workers.count == 3)
    }
}
