import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// A writer whose outcome is unknown may still be editing its folder. Nothing else may take that
/// folder until the exit is confirmed, whichever lead asks, however often the host restarts and
/// however the folder is named.
@Suite("Orchestrator writer exclusion", .integrationTimeLimit)
struct OrchestratorWriterExclusionTests {
    /// A new owner reading the same files, as after a host restart.
    final class Restarted {
        let owner: OrchestratorOwner
        let effects = Locked<[OrchestratorOwner.Effect]>([])
        init(_ f: OrchestratorOwnerTests.Fixture) {
            let effects = effects
            owner = OrchestratorOwner(directory: f.root.appendingPathComponent("orchestrators")) { effect in
                effects.withValue { $0.append(effect) }
            }
            owner.setModels(ScratchServer.standInModels)
        }
        var launches: [OrchestratorOwner.Launch] {
            effects.withValue { $0.compactMap { if case let .launch(launch) = $0 { return launch }; return nil } }
        }
        var workers: [OrchestratorOwner.Launch] { launches.filter { $0.space != nil } }

        /// Starts a lead on a new team and has it assign one engineer to `space`.
        @discardableResult func assign(_ name: String, in space: Space, team: OrchestratorID = OrchestratorID()) throws -> OrchestratorID {
            _ = try owner.request(.message(team, operationID: UUID(), expectedRevision: 0, text: "Investigate \(name)"))
            let lead = try #require(launches.last { $0.space == nil && $0.team == team })
            _ = try owner.tool(.assign(operationID: UUID(), engineer: name, expertise: "Delivery", initiative: nil,
                                       spaceID: space.id, title: "Inspect \(name)", prompt: "Inspect", model: nil),
                               agent: lead.turn.agent, spaces: [space])
            return team
        }
    }

    private func alias(of space: Space, in f: OrchestratorOwnerTests.Fixture) throws -> [Space] {
        let link = f.root.appendingPathComponent("AtlasLink").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: space.path)
        return [Space(name: "Link", path: link),
                Space(name: "Dots", path: space.path + "/../Atlas/."),
                Space(name: "Slash", path: space.path + "/")]
    }

    @Test func anUnknownWriterKeepsItsFolderAcrossRepeatedRestartsForEveryLeadAndAlias() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        _ = try f.assign("Rowan")
        let aliases = try alias(of: f.space, in: f)
        let elsewhere = f.root.appendingPathComponent("Elsewhere")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: false)
        let other = Space(name: "Elsewhere", path: elsewhere.path)

        for _ in 0..<3 {
            let next = Restarted(f)
            #expect(try next.owner.request(.read(f.id)).assignments.first?.phase == .unknown)
            for space in [f.space] + aliases {
                let team = try next.assign("Kai", in: space)
                #expect(try next.owner.request(.read(team)).assignments.map(\.phase) == [.queued])
            }
            #expect(next.workers.isEmpty, "No other lead may write where the outcome is unknown")

            // The same lead, released from its hold by a new message, is held to the same rule.
            let revision = try #require(next.owner.request(.read(f.id)).leads.first?.revision)
            _ = try next.owner.request(.message(f.id, operationID: UUID(), expectedRevision: revision, text: "Try another engineer"))
            let lead = try #require(next.launches.last { $0.team == f.id && $0.space == nil })
            _ = try next.owner.tool(.assign(operationID: UUID(), engineer: "Taylor", expertise: "Delivery", initiative: nil,
                                            spaceID: f.space.id, title: "Retry", prompt: "Retry", model: nil),
                                    agent: lead.turn.agent, spaces: [f.space])
            #expect(next.workers.isEmpty)

            // An unrelated folder is unaffected.
            let free = try next.assign("Mira", in: other)
            #expect(next.workers.map(\.team) == [free])
            next.owner.finish(try #require(next.workers.first).turn.agent, result: .success("Done"))
        }
    }

    @Test func aStoppedWriterThatNeverConfirmedStaysReservedThroughResumeAndRestart() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        _ = try f.assign("Rowan")
        _ = try f.send("Stop")
        #expect(try f.read().assignments.map(\.phase) == [.stopping])

        let next = Restarted(f)
        #expect(try next.owner.request(.read(f.id)).assignments.map(\.phase) == [.unknown])
        let revision = try #require(next.owner.request(.read(f.id)).leads.first?.revision)
        #expect(throws: OrchestrationError.self) {
            try next.owner.request(.message(f.id, operationID: UUID(), expectedRevision: revision, text: "Resume"))
        }
        let team = try next.assign("Kai", in: f.space)
        #expect(try next.owner.request(.read(team)).assignments.map(\.phase) == [.queued])
        #expect(next.workers.isEmpty)
    }

    @Test func anUnconfirmedExitReservesTheFolderForANewOwnerButAConfirmedStopReleasesIt() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        _ = try f.assign("Rowan")
        let rowan = try #require(f.workers.first)
        f.owner.finish(rowan.turn.agent, result: .failure(OrchestratorTurnFailure.exitUnconfirmed))
        #expect(try f.read().assignments.map(\.phase) == [.unknown])

        let next = Restarted(f)
        let blocked = try next.assign("Kai", in: f.space)
        #expect(next.workers.isEmpty)
        #expect(try next.owner.request(.read(blocked)).assignments.map(\.phase) == [.queued])

        // A confirmed exit is the proof that releases a folder, for the lead waiting on it.
        let g = try OrchestratorOwnerTests.Fixture()
        _ = try g.assign("Rowan")
        let live = OrchestratorID()
        _ = try g.owner.request(.message(live, operationID: UUID(), expectedRevision: 0, text: "Second"))
        guard case let .launch(lead) = g.effects.withValue({ $0.last }) else { Issue.record("No second lead"); return }
        _ = try g.owner.tool(.assign(operationID: UUID(), engineer: "Kai", expertise: "Delivery", initiative: nil,
                                     spaceID: g.space.id, title: "Wait", prompt: "Wait", model: nil),
                             agent: lead.turn.agent, spaces: [g.space])
        #expect(g.workers.count == 1)
        g.owner.finish(try #require(g.workers.first).turn.agent, result: .success("Done"))
        #expect(g.workers.count == 2 && g.workers.last?.team == live)
    }

    @Test func eachLegacyHoldEndsOnlyWithItsOwnExitAndKeepsKnownWritersExcluded() throws {
        let f = try OrchestratorOwnerTests.Fixture()
        let spaces = try ["North", "South", "East"].map { name in
            let folder = f.root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            return Space(name: name, path: folder.path)
        }
        for space in spaces {
            _ = try f.owner.tool(.assign(operationID: UUID(), engineer: space.name, expertise: "Delivery", initiative: nil,
                                         spaceID: space.id, title: "Write", prompt: "Write", model: nil),
                                 agent: f.lead, spaces: [space])
        }
        try #require(f.workers.count == 3)
        let jobs = try f.workers.map { try #require($0.turn.assignment) }
        // An older host has already discarded the deliveries. Both missing and empty
        // folder records are ambiguous for an assignment with no readOnly field.
        let db = try OrchestratorStore(directory: f.root.appendingPathComponent("orchestrators"))
        var team = try JSONDecoder().decode(OrchestratorTeam.self, from: #require(try db.load(f.id)))
        let entries = team.interruptForRestart()
        team.writerFolders?[jobs[0].rawValue] = nil
        team.writerFolders?[jobs[1].rawValue] = []
        let revision = team.summary.revision
        team.summary.revision += 1
        try db.save(summary: team.summary, expectedRevision: revision, state: JSONEncoder().encode(team), entries: entries)

        let next = Restarted(f)
        let free = try next.assign("Kai", in: f.space)
        let alias = Space(name: "East again", path: spaces[2].path + "/.")
        let held = try next.assign("Rue", in: alias)
        #expect(next.workers.isEmpty)
        next.owner.confirmedExit(jobs[0], marker: f.workers[1].marker)
        next.owner.confirmedExit(jobs[1], marker: f.workers[1].marker)
        #expect(next.workers.isEmpty, "The first writer still has no known folder")
        next.owner.confirmedExit(jobs[0], marker: f.workers[0].marker)
        #expect(next.workers.map(\.team) == [free], "No further restart is needed")
        #expect(try next.owner.request(.read(held)).assignments.map(\.phase) == [.queued])
        next.owner.confirmedExit(jobs[2], marker: f.workers[2].marker)
        #expect(next.workers.map(\.team) == [free, held])
    }

    @Test func storedTeamsWithoutReservationsStillDecode() throws {
        var team = OrchestratorTeam(summary: .init(id: OrchestratorID(), name: "Old"))
        #expect(team.writerFolders == nil)
        let old = try JSONDecoder().decode(OrchestratorTeam.self, from: JSONEncoder().encode(team))
        #expect(old.writerFolders == nil)
        team.writerFolders = ["a": ["path:/x"]]
        #expect(try JSONDecoder().decode(OrchestratorTeam.self, from: JSONEncoder().encode(team)).writerFolders == team.writerFolders)
        #expect(OrchestratorOwner.writerKeys("/tmp/../tmp").first == OrchestratorOwner.writerKeys("/tmp").first)
    }
}
