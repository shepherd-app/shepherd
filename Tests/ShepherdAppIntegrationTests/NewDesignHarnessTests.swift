import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp

/// New design's model picker offers what New thread's does, every harness that is on, and a design started on another
/// harness's model has its agent on that harness: the app's draft, through the background host, to the agent's record.
@Suite("New design's harnesses", .integrationTimeLimit)
struct NewDesignHarnessTests {
    /// Kestrel as the host lists it, with a model of its own; its agent starts nothing.
    private struct ListedKestrel: AgentHarness {
        var id: AgentEngine { .kestrel }
        var name: String { "Kestrel" }
        var note: String { "Experimental" }
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func models() -> ModelListing {
            ModelListing(models: ["acme/large"], defaultModel: "acme/large", thinkingLevels: ["acme/large": ["off", "high"]],
                         contexts: ["acme/large": "200K"], withoutImages: [])
        }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            SessionCommand(argv: ["/bin/sh", "-c", "sleep 30"], env: [:])
        }
    }

    @MainActor
    @Test func newDesignOffersEveryHarnessAndItsAgentStartsOnThePickedOne() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        app.settings.designToolEnabled = true
        app.settings.harnesses = ["kestrel": true]
        app.server.harnesses[.kestrel] = ListedKestrel()
        let vm = try await app.start(with: Fixture.state(spaces: [], agents: []))
        app.server.setHarnesses(["kestrel": true])
        vm.openNewDesign()
        // Opening the picker reads the harnesses' models again, as the chip does, until the host offers Kestrel's.
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline, vm.newDesign.listing?.models.contains("kestrel:acme/large") != true {
            await vm.newDesign.refreshModels(vm)
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(vm.newDesign.harnessPicker?.harnesses.contains { $0.id == .kestrel } == true, "Kestrel in the picker's rail")
        #expect(vm.newDesign.listing?.models.contains("kestrel:acme/large") == true, "Kestrel's models, led by its harness")
        #expect(vm.newDesign.harnessPicker?.harnesses.first?.id == .pi, "pi's first, as New thread's")

        vm.newDesign.setModel("kestrel:acme/large")
        #expect(vm.newDesign.harnessName == "Kestrel", "the chip names the harness")
        #expect(vm.newDesign.thinkingLevels().contains(.high), "the levels Kestrel's model takes")
        vm.newDesign.setThinking(.high)
        vm.newDesign.brief = "A checkout funnel"
        vm.newDesign.send(vm)
        try await eventuallyOnMain("the design's agent") { app.server.state.agents.contains { $0.designID != nil } }
        let agent = try #require(app.server.state.agents.first { $0.designID != nil })
        #expect(agent.engine == .kestrel && agent.model == "acme/large" && agent.thinkingLevel == .high, "\(agent)")
        try await eventuallyOnMain("the design to name its agent") { app.server.state.designs.first { $0.id == agent.designID }?.agentID == agent.id }
    }
}
