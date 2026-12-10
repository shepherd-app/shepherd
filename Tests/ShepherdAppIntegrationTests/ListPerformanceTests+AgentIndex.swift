import Foundation
import Testing
@testable import ShepherdApp

extension ListPerformanceTests {
    /// Reading the selected agent is one index hit, not a scan over every agent copying each into being: a thousand reads
    /// retire a hundredth of the instructions the scan did over a 300-agent fleet (2,242M against 18M).
    @Test func readingTheSelectedAgentDoesNotScanTheFleet() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start(with: ListFixtures.fleet(in: app.dir))
        let agents = vm.state.agents
        try #require(agents.count > 250)
        vm.selectedAgentID = agents[250].id
        #expect(vm.selectedAgent?.id == agents[250].id, "the index names the selected agent")

        let start = ListPerf.instructions()
        var found = 0
        for _ in 0..<1000 {
            if vm.selectedAgent?.id == agents[250].id { found += 1 }
        }
        let retired = ListPerf.instructions() - start
        #expect(found == 1000, "every read found the selected agent")
        #expect(retired <= 200, "a thousand reads retired \(retired)M instructions")

        // The index follows the fleet: a reordered fleet still names the same agent, and a gone one reads nil through
        // `agent(id:)` (adoption itself re-picks a selection, as it did before the index).
        var reordered = vm.state
        reordered.agents.reverse()
        vm.adopt(reordered)
        #expect(vm.selectedAgent?.id == agents[250].id, "a reordered fleet still names the selected agent")
        var removed = vm.state
        removed.agents.removeAll { $0.id == agents[250].id }
        vm.adopt(removed)
        #expect(vm.agent(id: agents[250].id) == nil, "a removed agent reads nil, not a neighbour")
    }
}
