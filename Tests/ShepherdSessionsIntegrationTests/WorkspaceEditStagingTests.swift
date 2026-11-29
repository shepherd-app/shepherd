import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
@testable import ShepherdSessions

/// Space edits and thread creation stage and write the workspace off the server queue, as a
/// rename does, instead of encoding and replacing state.json inside a queue turn.
@Suite(.integrationTimeLimit)
struct WorkspaceEditStagingTests {
    @Test func spaceEditsAndThreadCreationDoNotHoldTheServerQueueWhileTheWriteIsBlocked() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        let space = Fixture.space(), existing = Fixture.agent(in: space), created = Fixture.agent(in: space, name: "new")
        try await r.host.seed(Fixture.workspace([existing], space: space))
        let before = r.server.state
        let client = try await r.raw()
        // Every staged write waits behind this; the server queue itself stays free.
        let gate = DispatchSemaphore(value: 0)
        r.server.logicalProjectFiles.async { gate.wait() }
        defer { gate.signal() }

        let edit = Task { try await r.server.editProject(space.id, edit: ProjectEdit(name: "Renamed")) }
        try await eventually("space edit admitted") { try await r.server.enqueue { r.server.stateWritesInFlight == 1 } }
        let create = Task { try await r.server.addAgent(created.agent, withTab: created.tab) }
        try await eventually("thread creation admitted behind the edit") { try await r.server.enqueue { r.server.stateWritesInFlight == 2 } }
        let hide = Task { try await r.server.performSpaceLifecycle(.setSidebarHidden(hidden: true), on: space.id) }
        try await eventually("sidebar edit admitted behind both") { try await r.server.enqueue { r.server.stateWritesInFlight == 3 } }

        // An unrelated request is answered now, from the last committed state: nothing of the
        // blocked writes is published or on disk yet.
        try client.send(.stateFetch(id: 7))
        let replies = try await client.frames(until: { if case .state(7, _) = $0 { true } else { false } })
        #expect(replies.last == .state(id: 7, state: before))
        #expect(r.server.state == before)
        #expect(try r.host.persisted() == before)

        gate.signal()
        let result = try await edit.value
        try await create.value
        try await hide.value
        #expect(result.name == "Renamed")
        let after = r.server.state
        #expect(after.spaces.first?.name == "Renamed" && after.spaces.first?.sidebarHidden == true, "no edit overwrote another")
        #expect(after.agents.map(\.id) == [existing.agent.id, created.agent.id])
        #expect(after.tabs.map(\.id) == [existing.tab.id, created.tab.id])
        #expect(try r.host.persisted() == after)

        try await eventually("last commit published") { r.host.broadcasts.current.last == after }
        // Each commit published in admission order, and the creation never appeared without the edit before it.
        let published = r.host.broadcasts.current
        let renamed = try #require(published.firstIndex { $0.spaces.first?.name == "Renamed" })
        let added = try #require(published.firstIndex { $0.agents.count == 2 })
        let hidden = try #require(published.firstIndex { $0.spaces.first?.sidebarHidden == true })
        #expect(renamed < added && added < hidden)
        #expect(published[renamed].agents.count == 1)
        try await eventually("admission slots released") { try await r.server.enqueue { r.server.stateWritesInFlight == 0 } }
    }

    @Test func aFailedSpaceEditOrThreadCreationReportsItPublishesNothingAndLeavesTheWorkspaceRecoverable() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space(), other = Fixture.space("other"), existing = Fixture.agent(in: space), created = Fixture.agent(in: space, name: "new")
        var seeded = Fixture.workspace([existing], space: space)
        seeded.spaces.append(other)
        try await h.seed(seeded)
        let before = h.server.state
        let backup = h.dir.appendingPathComponent("before.json")
        try FileManager.default.moveItem(at: h.stateURL, to: backup)
        // The replacement of state.json fails after the candidate is staged.
        try FileManager.default.createDirectory(at: h.stateURL, withIntermediateDirectories: false)

        await #expect(throws: SessionServerError.self) { try await h.server.editProject(space.id, edit: ProjectEdit(name: "Unwritten")) }
        await #expect(throws: SessionServerError.self) { try await h.server.addAgent(created.agent, withTab: created.tab) }
        await #expect(throws: SessionServerError.self) { try await h.server.moveSpace(other.id, before: space.id) }
        await #expect(throws: SessionServerError.self) { try await h.server.performSpaceAction(.setSidebarHidden(hidden: true), on: space.id) }
        await drainMainQueue()
        #expect(h.server.state == before && h.broadcasts.current.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: h.dir.path).allSatisfy { !$0.hasPrefix(".logical-project-state-") })
        try await eventually("failed writers release admission") { try await h.server.enqueue { h.server.stateWritesInFlight == 0 } }

        try FileManager.default.removeItem(at: h.stateURL)
        try FileManager.default.moveItem(at: backup, to: h.stateURL)
        try await h.server.addAgent(created.agent, withTab: created.tab)
        _ = try await h.server.editProject(space.id, edit: ProjectEdit(name: "Recovered"))
        #expect(try h.persisted() == h.server.state)
        #expect(try h.persisted().agents.count == 2 && h.persisted().spaces.first?.name == "Recovered")
    }

    @Test func refusedEditsAndCreationsKeepTheirGuardsAndWriteNothing() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space(), existing = Fixture.agent(in: space)
        try await h.seed(Fixture.workspace([existing], space: space))
        let before = h.server.state
        let bytes = try Data(contentsOf: h.stateURL)
        let stray = Fixture.agent(in: Fixture.space("missing"))
        await #expect(throws: SessionServerError.self) { try await h.server.addAgent(stray.agent, withTab: stray.tab) }
        await #expect(throws: SessionServerError.self) { try await h.server.addAgent(existing.agent, withTab: existing.tab) }
        await #expect(throws: SessionServerError.self) { try await h.server.updateSpace(Fixture.space("missing")) }
        await #expect(throws: ProjectFileError.self) { try await h.server.editProject(SpaceID(), edit: ProjectEdit(name: "Nobody")) }
        await #expect(throws: ProjectFileError.self) { try await h.server.editProject(space.id, edit: ProjectEdit(name: "  ")) }
        await drainMainQueue()
        #expect(h.server.state == before && h.broadcasts.current.isEmpty)
        #expect(try Data(contentsOf: h.stateURL) == bytes)
    }

    @Test func aRestartedServerNeverCommitsAStagedThreadCreation() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space(), existing = Fixture.agent(in: space), created = Fixture.agent(in: space, name: "new")
        try await h.seed(Fixture.workspace([existing], space: space))
        let before = h.server.state
        let gate = DispatchSemaphore(value: 0)
        h.server.logicalProjectFiles.async { gate.wait() }
        defer { gate.signal() }
        let create = Task { try await h.server.addAgent(created.agent, withTab: created.tab) }
        try await eventually("creation admitted") { try await h.server.enqueue { h.server.stateWritesInFlight == 1 } }
        h.server.stop()
        try h.server.start()
        gate.signal()
        await #expect(throws: SessionServerError.self) { try await create.value }
        #expect(h.server.state == before)
        #expect(try h.persisted() == before)
    }
}
