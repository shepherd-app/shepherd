import Foundation
import Testing
import ShepherdCore

/// The dispatch record (`dispatches.json`) and the thread's `dispatchedFrom` keep decoding from older
/// files, and say what counts against the cap.
@Suite("Fleet dispatch record")
struct FleetDispatchRecordTests {
    static func record(_ state: FleetDispatchState = .running) -> FleetDispatchRecord {
        FleetDispatchRecord(id: UUID(), parentAgentID: AgentID(), parentHostID: UUID(), parentHostName: "MacBook Pro", parentTitle: "Ship it",
                            targetHostID: UUID(), targetHostName: "Mac mini", state: state, title: "Fix flaky test", task: "Fix it.",
                            repoKey: "github.com/acme/web", commitSHA: String(repeating: "a", count: 40), branch: "fleet/fix-flaky-test",
                            reasonCodes: [FleetPlacementReason(.mostRoom, ratio: 3.4)], createdAt: 1_000)
    }

    @Test func legacyBranchFactsDecodeWithoutAnOriginError() throws {
        let data = Data(#"{"branch":"fleet/check-payments","ahead":2,"pushed":true,"filesChanged":1,"insertions":2,"deletions":0}"#.utf8)
        let facts = try JSONDecoder().decode(FleetBranchFacts.self, from: data)
        #expect(facts.pushed && facts.originCheckFailed == nil)
    }

    @Test func aThreadStartDecodesWithDefaultsAndIsWrittenOnlyWhenSet() throws {
        let plain = Self.record(.running)
        let written = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
        #expect(plain.start == nil && !written.contains("\"start\""))
        let start = try JSONDecoder().decode(FleetThreadStart.self, from: Data("{}".utf8))
        #expect(start == FleetThreadStart(place: .newWorktree), "nothing said is a new worktree from the base")
        let unknown = try JSONDecoder().decode(FleetThreadStart.self, from: Data(#"{"place":"a-place-from-a-newer-build","base":"origin/main"}"#.utf8))
        #expect(unknown.place == .newWorktree && unknown.base == "origin/main")
    }

    @Test func anOlderOrBareFileDecodesWithDefaults() throws {
        let id = UUID(), host = UUID()
        let json = #"{"id":"\#(id.uuidString)","parentHostID":"\#(host.uuidString)","state":"a-state-from-a-newer-build"}"#
        let record = try JSONDecoder().decode(FleetDispatchRecord.self, from: Data(json.utf8))
        #expect(record.id == id && record.kind == .agentDispatch && record.reasonCodes.isEmpty && record.title.isEmpty)
        #expect(record.state == .failed, "a state this build doesn't know is never resumed")
        #expect(record.lastThreadEventAt == nil && record.hostRunningDispatches == nil)
        #expect(record.comparisonBranch == nil && record.closeReport == nil && record.titleRevision == nil)
        #expect(record.without.isEmpty, "a record from before a Mac could start a thread without an MCP server names none")
        #expect(!String(decoding: try JSONEncoder().encode(Self.record()), as: UTF8.self).contains("\"without\""), "written only when set")
    }

    @Test func onlyWorkInTheAirOrOnAMacCountsAgainstTheCap() {
        let counted = FleetDispatchState.allCases.filter(\.isInFlight)
        #expect(Set(counted) == [.placing, .waitingRoom, .waitingWake, .preparing, .running])
        #expect(Set(FleetDispatchState.allCases.filter { !$0.isLive }) == [.done, .failed, .cancelled])
    }

    @Test func theLogDropsTheTextOfTheTaskAndTheResult() {
        var record = Self.record()
        record.resultText = "secret-looking text"
        #expect(record.summary.task.isEmpty && record.summary.resultText == nil && record.summary.title == record.title)
    }

    @Test func neverSentDefaultsToUnknownAndStaysOutOfSummaries() throws {
        var record = Self.record()
        let old = try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(record))
        #expect(old.neverSent == nil)
        record.neverSent = true
        let saved = try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(record))
        #expect(saved.neverSent == true)
        #expect(saved.summary.neverSent == nil)
    }

    @Test func dispatchedFromIsWrittenOnlyWhenSetAndDecodesWithoutIt() throws {
        var agent = Agent(name: "Fix flaky test", spaceID: SpaceID(), tabID: TabID())
        let plain = String(decoding: try JSONEncoder().encode(agent), as: UTF8.self)
        #expect(!plain.contains("dispatchedFrom"))
        #expect(try JSONDecoder().decode(Agent.self, from: Data(plain.utf8)).dispatchedFrom == nil)
        let from = DispatchedFrom(hostID: UUID(), hostName: "MacBook Pro", agentID: AgentID(), agentTitle: "Ship it", dispatchID: UUID(), at: 5)
        agent.dispatchedFrom = from
        #expect(try JSONDecoder().decode(Agent.self, from: JSONEncoder().encode(agent)).dispatchedFrom == from)
    }

    @Test func startedByIsWrittenOnlyWhenSetAndDecodesWithoutIt() throws {
        var agent = Agent(name: "Split slow UI tests", spaceID: SpaceID(), tabID: TabID())
        let plain = String(decoding: try JSONEncoder().encode(agent), as: UTF8.self)
        #expect(!plain.contains("startedBy"))
        #expect(try JSONDecoder().decode(Agent.self, from: Data(plain.utf8)).startedBy == nil)
        let started = StartedBy(agentID: AgentID(), agentTitle: "Speed up checkout CI", at: 5, depth: 2)
        agent.startedBy = started
        #expect(try JSONDecoder().decode(Agent.self, from: JSONEncoder().encode(agent)).startedBy == started)
        let older = try JSONEncoder().encode(started)
        #expect(!String(decoding: older, as: UTF8.self).contains("asksFirst"))
        #expect(try JSONDecoder().decode(StartedBy.self, from: older).asksFirst == nil)
        agent.startedBy?.asksFirst = true
        #expect(try JSONDecoder().decode(Agent.self, from: JSONEncoder().encode(agent)).startedBy?.asksFirst == true)
    }

    /// A thread keeps the engine it started on across a relaunch, one this build does not have included: its
    /// conversation is in that harness's format, so pi must not open it. One from before engines runs on pi.
    @Test func engineIsWrittenOnlyWhenSetAndAnUnknownOneIsKept() throws {
        var agent = Agent(name: "Fix refund retries", spaceID: SpaceID(), tabID: TabID())
        let plain = String(decoding: try JSONEncoder().encode(agent), as: UTF8.self)
        #expect(!plain.contains("engine"))
        let old = try JSONDecoder().decode(Agent.self, from: Data(plain.utf8))
        #expect(old.engine == nil && old.runsOnPi)
        agent.engine = .kestrel
        let saved = try JSONEncoder().encode(agent)
        #expect(try JSONDecoder().decode(Agent.self, from: saved).engine == .kestrel)
        let newer = String(decoding: saved, as: UTF8.self).replacingOccurrences(of: "\"kestrel\"", with: "\"osprey\"")
        let unknown = try JSONDecoder().decode(Agent.self, from: Data(newer.utf8))
        #expect(unknown.engine == AgentEngine(rawValue: "osprey") && !unknown.runsOnPi)
    }

    /// A side chat (`/btw`) keeps whose it is across a relaunch, and no thread list holds it.
    @Test func sideChatOfIsWrittenOnlyWhenSetAndKeepsTheSideChatOutOfTheThreadLists() throws {
        let space = Space(name: "payments", path: "/repo")
        let thread = Agent(name: "Fix refund retries", spaceID: space.id, tabID: TabID())
        var sideChat = Agent(name: "Side chat", spaceID: space.id, tabID: TabID())
        let plain = String(decoding: try JSONEncoder().encode(sideChat), as: UTF8.self)
        #expect(!plain.contains("sideChatOf"))
        #expect(try JSONDecoder().decode(Agent.self, from: Data(plain.utf8)).sideChatOf == nil)
        sideChat.sideChatOf = thread.id
        #expect(try JSONDecoder().decode(Agent.self, from: JSONEncoder().encode(sideChat)).sideChatOf == thread.id)

        let state = ShepherdState(spaces: [space], agents: [thread, sideChat])
        #expect(state.isSidebarThread(thread) && state.isSidebarThread(thread, workers: []))
        #expect(!state.isSidebarThread(sideChat) && !state.isSidebarThread(sideChat, workers: []))
        #expect(state.isOrdinaryThread(sideChat), "it still runs, retries and recovers as a thread does")
    }

    /// A thread's group outlives a relaunch, and a thread in none writes nothing for it (an older state file reads as none).
    @Test func aThreadsGroupIsWrittenOnlyWhenSet() throws {
        var agent = Agent(name: "Speed up checkout CI", spaceID: SpaceID(), tabID: TabID())
        let plain = String(decoding: try JSONEncoder().encode(agent), as: UTF8.self)
        #expect(!plain.contains("group"))
        #expect(try JSONDecoder().decode(Agent.self, from: Data(plain.utf8)).group == nil)
        agent.group = ThreadGroup(id: "launch", name: "Checkout launch")
        #expect(try JSONDecoder().decode(Agent.self, from: JSONEncoder().encode(agent)).group == agent.group)
    }
}
