import Foundation
import ShepherdCore
import ShepherdProtocol
import Testing
@testable import ShepherdSidebar

/// The sidebar's readers each build the source; a state that did not change is derived once for all of them
/// (`SidebarPresentationSlot`), not copied again per read, per child refresh and per cache compare.
struct SidebarPresentationSlotTests {
    private func agent(_ name: String, _ status: AgentStatus = .idle) -> Agent {
        Agent(name: name, spaceID: SpaceID(), tabID: TabID(), paneID: PaneID(), status: status)
    }

    private func child(running: Bool) -> ChildRun {
        ChildRun(runID: "run", label: "worker", state: running ? "running" : "completed")
    }

    @Test func manyReadsOfAnUnchangedStateDeriveItOnce() {
        let state = ShepherdState(agents: (0..<50).map { agent("a\($0)") })
        var slot = SidebarPresentationSlot()
        let first = slot.presentationState(state, children: [:])
        for _ in 0..<20 { #expect(slot.presentationState(state, children: [:]) == first) }
        #expect(slot.derivations == 1)
    }

    @Test func aChangedStateOrChildRowDerivesAgainAndMatchesTheUncachedAnswer() {
        var state = ShepherdState(agents: [agent("parent"), agent("other")])
        var slot = SidebarPresentationSlot()
        let parent = state.agents[0].id
        #expect(slot.presentationState(state, children: [:]).agents[0].status == .idle)

        let children = [parent: [child(running: true)]]
        let working = slot.presentationState(state, children: children)
        #expect(working == SidebarSource.presentationState(state, children: children))
        #expect(working.agents[0].status == .working, "a live child makes its idle parent Working")
        #expect(slot.derivations == 2)

        state.agents[1].status = .blocked
        let changed = slot.presentationState(state, children: children)
        #expect(changed == SidebarSource.presentationState(state, children: children))
        #expect(changed.agents[1].status == .blocked)
        #expect(slot.derivations == 3)

        #expect(slot.presentationState(state, children: [:]).agents[0].status == .idle, "the children went away")
        #expect(slot.derivations == 4)
    }
}
