import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
@testable import ShepherdSidebar

/// Every sidebar reader builds the source: the body, the tree, the walk, the palette and each projection change. The agent
/// list it copies is derived once per change, not once per read.
@Suite("Sidebar source derivation", .mainActorExclusive)
@MainActor
struct SidebarSourceDerivationTests {
    @Test func readingTheSourceAgainDerivesNothingUntilItsInputsChange() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("one", path: app.dir.appendingPathComponent("one").path)
        let fixtures = (0..<3).map { Fixture.agent("agent-\($0)", in: space, order: $0) }
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: fixtures))

        _ = vm.sidebarSource
        let settled = vm.sidebarLocalPresentation.derivations
        for _ in 0..<10 {
            _ = vm.sidebarSource
            _ = vm.sidebarLists
            _ = vm.sidebarTree
            vm.reconcileSidebarCompletions()
        }
        #expect(vm.sidebarLocalPresentation.derivations == settled, "ten more reads of unchanged inputs copy nothing")

        let child = ChildRun(runID: "run", label: "worker", state: "running")
        vm.childRuns.apply(agentID: fixtures[1].agent.id, children: [child])
        _ = vm.sidebarSource
        #expect(vm.sidebarLocalPresentation.derivations > settled, "a child row is an input")
        #expect(vm.sidebarLists.working.map(\.title) == ["agent-1"])
    }
}
