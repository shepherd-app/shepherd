import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// An ordinary thread makes designs and design systems itself (`design_create`, `system_create`,
/// `design_list` in `shepherd-design.ts`) over the extension socket, and the app's Designs and
/// Design systems pages list them: the host's design listing (`RemoteDesignService.list`) is what
/// both read.
@Suite("Thread design creation", .integrationTimeLimit)
struct ThreadDesignCreationTests {
    struct Workspace {
        var h: ScratchServer
        var repo: URL
        var space: SpaceID
        var thread: AgentID
        var drawer: AgentID
        /// An ordinary thread in another space.
        var stranger: AgentID
    }

    /// A project with a stylesheet, an ordinary thread in it, a design's agent, and a thread in another space.
    private func workspace() async throws -> Workspace {
        let h = try ScratchServer.fresh()
        let repo = try makeScratchRepo(files: ["web/static/tokens.css": DesignSystemTests.stylesheet])
        let space = Fixture.space("dashboard-web", path: repo.path)
        let thread = Fixture.agent(in: space, name: "implementation")
        var drawer = Fixture.agent(in: space, name: "Settings")
        let drawn = DesignID()
        drawer.agent.designID = drawn
        let elsewhere = Fixture.space("marketing-site", path: repo.path)
        let stranger = Fixture.agent(in: elsewhere, name: "marketing")
        var state = Fixture.workspace([thread, drawer], space: space)
        state.spaces.append(elsewhere)
        state.tabs.append(stranger.tab)
        state.agents.append(stranger.agent)
        try await h.seed(state)
        _ = try await h.server.createDesign(Design(id: drawn, name: "Settings", agentID: drawer.agent.id, createdAt: 1_000))
        h.server.setDesignsServed(true)
        await drainMainQueue()
        return Workspace(h: h, repo: repo, space: space.id, thread: thread.agent.id, drawer: drawer.agent.id, stranger: stranger.agent.id)
    }

    private static func system(base: UInt64? = nil, title: String? = nil) -> DesignSystemWrite {
        DesignSystemWrite(namespace: "acme-web", title: title, tokens: DesignSystemTests.tokens,
                          files: ["README.md": .string("# acme-web\n")], sources: ["web/static/tokens.css"],
                          install: true, baseRevision: base)
    }

    private func listing(_ h: ScratchServer) async throws -> RemoteDesignListing? {
        guard case .listing(let listing) = try await RemoteDesignService(server: h.server).answer(.list) else { return nil }
        return listing
    }

    @Test func aThreadCreatesADesignSystemAndADesignInItThatTheDesignsPagesList() async throws {
        let w = try await workspace()
        defer { w.h.stop() }
        let repoBefore = DesignTests.contents(of: w.repo)
        let client = try ExtensionClient(path: w.h.socketPath)

        // system_create: read from the thread's space and kept as that space's, owned by no design (no build, no chat).
        let designsBefore = w.h.server.state.designs
        try client.send(.designSystemCreate(id: 1, agentID: w.thread, system: Self.system()))
        guard case .designSystemWritten(1, let written) = try await client.reply() else { Issue.record("no system"); return }
        #expect(w.h.server.state.designs == designsBefore && written.installed == nil)
        #expect(written.changed && written.summary.info.ownerDesignID == nil && written.summary.info.spaceID == w.space)
        #expect(written.summary.info.sources == ["web/static/tokens.css"] && written.summary.info.syncedAt != nil)
        #expect(written.summary.counts == DesignSystemCounts(colors: 2, type: 1, lengths: 1, components: 1))

        // design_list's systems.
        try client.send(.designSystemList(id: 2, agentID: w.thread))
        guard case .designSystems(2, let systems) = try await client.reply() else { Issue.record("no systems"); return }
        #expect(systems.systems.contains { $0.info.namespace == "acme-web" } && systems.installed.isEmpty)

        // design_create in it: a design in Designs, its system installed, no agent yet.
        try client.send(.designCreate(id: 3, agentID: w.thread, name: "  Checkout funnel ", systemNamespace: "acme-web"))
        guard case .design(3, let created) = try await client.reply() else { Issue.record("no design"); return }
        let design = try #require(w.h.server.state.designs.first { $0.id == created.designID })
        #expect(design.name == "Checkout funnel" && design.systemNamespace == "acme-web" && !design.buildsSystem && design.agentID == nil)
        #expect(created.index.title == "Checkout funnel" && created.boards.isEmpty)
        #expect(created.index.designSystems?.first?.namespace == "acme-web")
        try await eventually("the new design to reach the apps") {
            w.h.broadcasts.current.last?.designs.contains { $0.id == design.id } == true
        }

        // The thread then draws it with the design tools it already had.
        try client.send(.designWriteBoard(id: 4, agentID: w.thread, designID: design.id, path: "A.dc.html",
                                          source: DesignTests.board(), baseRevision: created.revision))
        guard case .designWritten(4, let board) = try await client.reply() else { Issue.record("no board"); return }
        #expect(board.changed && board.created == true)

        // What the Designs and Design systems pages read.
        let listed = try #require(try await listing(w.h))
        #expect(listed.designs.contains { $0.design.id == design.id && $0.design.systemNamespace == "acme-web" })
        #expect(listed.systems.contains { $0.info.namespace == "acme-web" && $0.info.revision == written.summary.info.revision })
        try client.send(.designList(id: 5, agentID: w.thread))
        guard case .designList(5, let designs, _) = try await client.reply() else { Issue.record("no designs"); return }
        #expect(designs.contains { $0.id == design.id })

        // A thread in the same space updates it; Re-sync reads that space again.
        try client.send(.designSystemCreate(id: 6, agentID: w.thread, system: Self.system(base: written.summary.info.revision, title: "Acme web")))
        guard case .designSystemWritten(6, let updated) = try await client.reply() else { Issue.record("no update"); return }
        #expect(updated.summary.info.title == "Acme web" && updated.summary.info.revision == written.summary.info.revision + 1)
        _ = try await w.h.server.resyncDesignSystem("acme-web")
        #expect(!w.h.server.state.designs.contains { $0.buildsSystem })

        // The repository was only read.
        #expect(DesignTests.contents(of: w.repo) == repoBefore)
    }

    @Test func refusedCreationsLeaveNothingBehindAndOnlyThreadsMayCreate() async throws {
        let w = try await workspace()
        defer { w.h.stop() }
        let client = try ExtensionClient(path: w.h.socketPath)
        let before = w.h.server.state.designs

        try client.send(.designCreate(id: 1, agentID: w.thread, name: "Pricing", systemNamespace: "no-such-system"))
        guard case .error(1, "no_such_system", _) = try await client.reply() else { Issue.record("made a design in a missing system"); return }
        try client.send(.designSystemCreate(id: 2, agentID: w.thread, system: DesignSystemWrite(
            namespace: "acme-web", tokens: .object(["colors": .string("not a list")]))))
        guard case .error(2, "invalid_tokens", _) = try await client.reply() else { Issue.record("wrote bad tokens"); return }
        try client.send(.designCreate(id: 3, agentID: w.thread, name: "   ", systemNamespace: nil))
        guard case .error(3, _, _) = try await client.reply() else { Issue.record("made a nameless design"); return }
        #expect(w.h.server.state.designs == before, "no design is left from a refusal")

        // A thread writes neither a design's system nor another space's thread's.
        let drawn = try #require(before.first { $0.agentID == w.drawer })
        _ = try await w.h.server.writeDesignSystem(DesignSystemWrite(namespace: "settings-ui", tokens: DesignSystemTests.tokens), for: drawn.id)
        try client.send(.designSystemCreate(id: 8, agentID: w.thread, system: DesignSystemWrite(namespace: "settings-ui", title: "Mine")))
        guard case .error(8, "not_your_system", _) = try await client.reply() else { Issue.record("a thread rewrote a design's system"); return }
        try client.send(.designSystemCreate(id: 9, agentID: w.thread, system: Self.system()))
        guard case .designSystemWritten(9, _) = try await client.reply() else { Issue.record("no system"); return }
        try client.send(.designSystemCreate(id: 10, agentID: w.stranger, system: Self.system(title: "Theirs")))
        guard case .error(10, "not_your_system", _) = try await client.reply() else { Issue.record("another space's thread rewrote it"); return }
        #expect(try await w.h.server.designSystem("acme-web").summary.info.title == "acme-web")

        // A design's own agent stays on its design.
        try client.send(.designCreate(id: 4, agentID: w.drawer, name: "Other", systemNamespace: nil))
        guard case .error(4, "not_a_thread", _) = try await client.reply() else { Issue.record("a design agent made a design"); return }
        try client.send(.designSystemCreate(id: 5, agentID: w.drawer, system: Self.system()))
        guard case .error(5, "not_a_thread", _) = try await client.reply() else { Issue.record("a design agent made a system"); return }

        w.h.server.setDesignsServed(false)
        try client.send(.designCreate(id: 6, agentID: w.thread, name: "Pricing", systemNamespace: nil))
        guard case .error(6, "design_disabled", _) = try await client.reply() else { Issue.record("made a design with the tool off"); return }
        try client.send(.designSystemList(id: 7, agentID: w.thread))
        guard case .error(7, "design_disabled", _) = try await client.reply() else { Issue.record("listed with the tool off"); return }
        #expect(w.h.server.state.designs == before)
    }

    @Test func automationRunsCannotCreateDesigns() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        var space = Fixture.space()
        space.hidden = true
        let run = Fixture.agent(in: space)
        try await h.seed(Fixture.workspace([run], space: space))
        h.server.setDesignsServed(true)
        let client = try ExtensionClient(path: h.socketPath)
        try client.send(.designCreate(id: 1, agentID: run.agent.id, name: "Pricing", systemNamespace: nil))
        guard case .error(1, "not_a_thread", _) = try await client.reply() else { Issue.record("an automation made a design"); return }
        try client.send(.designSystemCreate(id: 2, agentID: run.agent.id, system: Self.system()))
        guard case .error(2, "not_a_thread", _) = try await client.reply() else { Issue.record("an automation made a system"); return }
        #expect(h.server.state.designs.isEmpty)
    }
}
