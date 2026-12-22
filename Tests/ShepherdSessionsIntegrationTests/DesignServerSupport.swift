import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

extension ScratchServer {
    /// One space holding one agent, and a design nothing draws.
    func emptyDesign() async throws -> Design {
        let space = Fixture.space()
        try await seed(Fixture.workspace([Fixture.agent(in: space)], space: space))
        let design = Design(name: "Checkout funnel", createdAt: 1_000)
        _ = try await server.createDesign(design)
        await drainMainQueue()
        broadcasts.withValue { $0.removeAll() }
        return design
    }

    /// A space with a design, the agent that draws it, and an agent scoped to a different design.
    func drawnDesign() async throws -> (design: DesignID, drawer: AgentID, stranger: AgentID) {
        let space = Fixture.space()
        let designID = DesignID()
        var drawer = Fixture.agent(in: space, name: "Checkout funnel")
        drawer.agent.designID = designID
        var stranger = Fixture.agent(in: space, name: "another design agent")
        stranger.agent.designID = DesignID()
        try await seed(Fixture.workspace([drawer, stranger], space: space))
        _ = try await server.createDesign(Design(id: designID, name: "Checkout funnel", agentID: drawer.agent.id, createdAt: 1_000))
        await drainMainQueue()
        broadcasts.withValue { $0.removeAll() }
        return (designID, drawer.agent.id, stranger.agent.id)
    }
}
