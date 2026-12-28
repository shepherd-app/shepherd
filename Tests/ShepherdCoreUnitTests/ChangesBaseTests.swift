import Testing
@testable import ShepherdCore

/// The thread's base preference, everywhere Changes, the branch card and Update resolve it:
/// the worktree's own override, else the space's inherited base, else nothing (origin's default).
@Suite("Changes base preference")
struct ChangesBaseTests {
    private static func state(spaceBase: String?, override: String?) -> (ShepherdState, Agent) {
        let space = Space(name: "acme-web", path: "/acme-web", worktreeBase: spaceBase)
        let agent = Agent(name: "worker", spaceID: space.id, tabID: TabID(), worktreeBase: override)
        return (ShepherdState(spaces: [space], tabs: [], agents: [agent]), agent)
    }

    @Test func overrideBeatsInheritedBeatsNothing() {
        let (overridden, overAgent) = Self.state(spaceBase: "origin/release", override: "origin/main")
        #expect(overAgent.changesBase(in: overridden) == "origin/main")
        let (inherited, inAgent) = Self.state(spaceBase: "origin/release", override: nil)
        #expect(inAgent.changesBase(in: inherited) == "origin/release")
        let (bare, bareAgent) = Self.state(spaceBase: nil, override: nil)
        #expect(bareAgent.changesBase(in: bare) == nil)
    }

    @Test func anUnknownSpaceReadsNoBase() {
        let agent = Agent(name: "worker", spaceID: SpaceID(), tabID: TabID())
        #expect(agent.changesBase(in: ShepherdState(spaces: [], tabs: [], agents: [agent])) == nil)
    }
}
