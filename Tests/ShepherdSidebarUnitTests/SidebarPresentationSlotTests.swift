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

    private func child(_ state: String, paused: Bool? = nil) -> ChildRun {
        var run = ChildRun(runID: "run", label: "worker", state: state)
        run.paused = paused
        return run
    }

    @Test func onlyAChildStillAtWorkMakesItsParentLive() {
        let working = AgentID(), finished = AgentID(), paused = AgentID(), mixed = AgentID(), empty = AgentID()
        #expect(SidebarSource.liveParents([
            working: [child("running")],
            finished: [child("complete")],
            paused: [child("running", paused: true)],
            mixed: [child("complete"), child("running")],
            empty: [],
        ]) == [working, mixed])
    }

    @Test func manyReadsOfAnUnchangedStateDeriveItOnce() {
        let state = ShepherdState(agents: (0..<50).map { agent("a\($0)") })
        var slot = SidebarPresentationSlot()
        let first = slot.presentationState(state, liveParents: [])
        for _ in 0..<20 { #expect(slot.presentationState(state, liveParents: []) == first) }
        #expect(slot.derivations == 1)
    }

    @Test func aChangedStateOrLiveParentDerivesAgainAndMatchesTheUncachedAnswer() {
        var state = ShepherdState(agents: [agent("parent"), agent("other")])
        var slot = SidebarPresentationSlot()
        let parent = state.agents[0].id
        #expect(slot.presentationState(state, liveParents: []).agents[0].status == .idle)

        let live: Set<AgentID> = [parent]
        let working = slot.presentationState(state, liveParents: live)
        #expect(working == SidebarSource.presentationState(state, liveParents: live))
        #expect(working.agents[0].status == .working, "a live child makes its idle parent Working")
        #expect(slot.derivations == 2)

        state.agents[1].status = .blocked
        let changed = slot.presentationState(state, liveParents: live)
        #expect(changed == SidebarSource.presentationState(state, liveParents: live))
        #expect(changed.agents[1].status == .blocked)
        #expect(slot.derivations == 3)

        #expect(slot.presentationState(state, liveParents: []).agents[0].status == .idle, "the children went away")
        #expect(slot.derivations == 4)
    }
}
