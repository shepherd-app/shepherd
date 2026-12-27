import Foundation
import Testing
@testable import ShepherdCore

/// A delta put into the workspace it was made from gives the one it was made to, as a client reads both: over JSON.
@Suite("Workspace deltas")
struct ShepherdStateDeltaTests {
    private struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// What a client holding `old` makes of the delta to `new`.
    private func rebuilt(_ old: ShepherdState, _ new: ShepherdState) throws -> ShepherdState {
        try Fixture.roundTrip(ShepherdStateDelta(from: old, to: new)).applied(to: Fixture.roundTrip(old))
    }

    private func thread(_ index: Int, in space: SpaceID) -> (Agent, Tab) {
        let id = AgentID(), pane = LeafPane(cwd: "/tmp/\(index)", agentID: id)
        let tab = Tab(spaceID: space, order: index, layout: .leaf(pane))
        return (Agent(id: id, name: "thread \(index)", spaceID: space, tabID: tab.id, paneID: pane.id), tab)
    }

    private func workspace(_ count: Int) -> ShepherdState {
        let space = Space(name: "acme", path: "/tmp/acme")
        let threads = (0..<count).map { thread($0, in: space.id) }
        return ShepherdState(spaces: [space], tabs: threads.map(\.1), agents: threads.map(\.0))
    }

    /// A property added to `ShepherdState` fails here until it has a change below, and then until the delta carries it.
    @Test func everyPropertyOfTheWorkspaceIsCarried() throws {
        let key = ProjectExecutionKey(ownerID: UUID(), projectID: ProjectID(), operationID: UUID())
        let changes: [String: (inout ShepherdState) -> Void] = [
            "spaces": { $0.spaces.append(Space(name: "b", path: "/tmp/b")) },
            "tabs": { $0.tabs[0].order = 9 },
            "agents": { $0.agents[0].status = .working },
            "automations": { $0.automations = [Automation(name: "watch", prompt: "p", cwd: "/tmp")] },
            "designs": { $0.designs = [Design(name: "d", createdAt: 1)] },
            "projects": { $0.projects = [Project(name: "p")] },
            "projectSummaries": { $0.projectSummaries = [LogicalProjectSummary(Project(name: "p"))] },
            "projectExecutions": { $0.projectExecutions = [ProjectExecutionReceipt(key: key, phase: .cancelled, admittedAt: 1)] },
            "sidebarIcons": { $0.sidebarIcons = ["a": Data([1, 2])] },
            "sidebarIconRevision": { $0.sidebarIconRevision = UUID() },
            "chosenSpaceIcons": { $0.chosenSpaceIcons = ["a"] },
        ]
        let old = Fixture.state()
        #expect(Set(changes.keys) == Set(Mirror(reflecting: old).children.compactMap(\.label)),
                "give every property of ShepherdState a change here, and ShepherdStateDelta a property for it")
        for (name, change) in changes {
            var new = old
            change(&new)
            #expect(new != old, "\(name) did not change")
            #expect(try rebuilt(old, new) == Fixture.roundTrip(new), "\(name) set")
            #expect(try rebuilt(new, old) == Fixture.roundTrip(old), "\(name) set back")
        }
    }

    @Test func oneThreadsStatusIsThatThreadAlone() throws {
        let old = workspace(300)
        var new = old
        new.agents[120].status = .working
        let delta = ShepherdStateDelta(from: old, to: new)
        #expect(delta.agents?.set?.map(\.id) == [old.agents[120].id])
        #expect(delta.agents?.order == nil && delta.agents?.removed == nil)
        let bytes = try JSONEncoder().encode(delta).count, whole = try JSONEncoder().encode(new).count
        #expect(bytes * 100 < whole, "\(bytes) B against \(whole) B whole")
    }

    @Test func nothingChangedIsAnEmptyDelta() throws {
        let state = workspace(5)
        #expect(String(decoding: try JSONEncoder().encode(ShepherdStateDelta(from: state, to: state)), as: UTF8.self) == "{}")
        #expect(try rebuilt(state, state) == Fixture.roundTrip(state))
    }

    /// 40 runs of 25 random edits each: threads and nested spaces added, removed, moved, renamed, changed, several at once.
    @Test(arguments: 0..<40) func randomEditsRebuildTheSameWorkspace(_ seed: Int) throws {
        var random = Seeded(state: UInt64(seed)), state = workspace(seed % 12), held = try Fixture.roundTrip(state), made = 100
        for step in 0..<25 {
            let old = state
            for _ in 0..<Int.random(in: 1...4, using: &random) {
                switch Int.random(in: 0..<11, using: &random) {
                case 0:
                    let parent = state.spaces.randomElement(using: &random)!
                    state.spaces.insert(Space(name: "s\(step)", path: "/tmp/s\(step)", parentID: parent.id, parentIsExplicit: true),
                                        at: Int.random(in: 0...state.spaces.count, using: &random))
                case 1, 2:
                    made += 1
                    let (agent, tab) = thread(made, in: state.spaces.randomElement(using: &random)!.id)
                    state.agents.insert(agent, at: Bool.random(using: &random) ? state.agents.count : 0)
                    state.tabs.append(tab)
                case 3 where !state.agents.isEmpty:
                    let gone = state.agents.remove(at: Int.random(in: 0..<state.agents.count, using: &random))
                    state.tabs.removeAll { $0.id == gone.tabID }
                case 4: state.agents.shuffle(using: &random)
                case 5: state.spaces.shuffle(using: &random)
                case 6 where state.spaces.count > 1: state.spaces.removeLast()
                case 7: state.agents.removeAll(); state.tabs.removeAll()
                case 8: state.automations = Bool.random(using: &random) ? [] : [Automation(name: "w\(step)", prompt: "p", cwd: "/tmp")]
                default:
                    guard let at = state.agents.indices.randomElement(using: &random) else { continue }
                    state.agents[at].status = AgentStatus.allCases.randomElement(using: &random)!
                    state.agents[at].name = "renamed \(step)"
                    state.agents[at].checkout = AgentCheckout(branch: "b\(step)", changedFiles: step)
                    state.agents[at].lastActiveAt = 1_790_000_000_000.25 + Double(step)
                }
            }
            // The client goes on from what it rebuilt, never from the host's value.
            held = try Fixture.roundTrip(ShepherdStateDelta(from: old, to: state)).applied(to: held)
            #expect(try held == Fixture.roundTrip(state), "seed \(seed), step \(step)")
        }
    }

    @Test func aDeltaOfAnotherWorkspaceIsRefusedWhereItCannotFit() {
        let old = workspace(4)
        var removed = old, moved = old
        removed.agents.removeFirst()
        moved.agents.reverse()
        #expect(throws: ShepherdStateDelta.Mismatch.self) { try ShepherdStateDelta(from: old, to: removed).applied(to: workspace(4)) }
        #expect(throws: ShepherdStateDelta.Mismatch.self) { try ShepherdStateDelta(from: old, to: moved).applied(to: workspace(4)) }
    }

    /// A later host names a workspace property and a space field this build doesn't have: the rest is still used.
    @Test func whatALaterVersionAddsIsLeftOut() throws {
        let old = ShepherdState(spaces: [Space(id: SpaceID(rawValue: "s"), name: "one", path: "/tmp/s")])
        let json = #"{"later":{"set":[1]},"spaces":{"set":[{"id":"s","name":"two","path":"/tmp/s","hidden":false,"later":true}],"later":2}}"#
        let state = try JSONDecoder().decode(ShepherdStateDelta.self, from: Data(json.utf8)).applied(to: old)
        #expect(state.spaces == [Space(id: SpaceID(rawValue: "s"), name: "two", path: "/tmp/s")])
    }
}
