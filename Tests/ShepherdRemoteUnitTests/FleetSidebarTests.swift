import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// The Mac sidebar's thread groups on the iPhone and iPad: Needs you, Working, Done, Pinned and Recents, each thread once.
@Suite("Fleet sidebar: the Mac's groups on iPhone and iPad")
struct FleetSidebarTests {
    typealias F = FleetTests
    static let session = UUID(uuidString: "00000000-0000-4000-8000-0000000000aa")!
    static let next = UUID(uuidString: "00000000-0000-4000-8000-0000000000bb")!

    static func agent(_ id: String, _ status: AgentStatus, active: Double? = nil) -> Agent {
        var agent = F.agent(id, status)
        agent.lastActiveAt = active
        return agent
    }

    static func hosts(_ agents: [Agent], phase: RemoteHostPhase = .connected, automations: [Automation] = []) -> [FleetHost] {
        [F.host(F.studio, "Studio", phase, agents: agents, automations: automations)]
    }

    static func groups(_ state: FleetSidebarState, _ hosts: [FleetHost]) -> FleetSidebarGroups {
        state.groups(FleetModel(hosts: hosts, digests: [:]))
    }

    static func refs(_ rows: [FleetThreadRow]) -> [String] { rows.map(\.ref.agent.rawValue) }

    /// A state that has seen `agents` go from idle to their statuses on one connection.
    static func observed(_ agents: [Agent], pins: [FleetRef] = []) -> FleetSidebarState {
        var state = FleetSidebarState(pins: pins)
        state.reconcile(hosts(agents.map { var idle = $0; idle.status = .idle; return idle }), sessions: [F.studio: session])
        state.reconcile(hosts(agents), sessions: [F.studio: session])
        return state
    }

    @Test func supervisionIncludesPinsButSkipsOfflineAndProjectThreads() {
        let waiting = Self.agent("waiting", .blocked, active: 30)
        let pinned = Self.agent("pinned", .blocked, active: 20)
        var project = Self.agent("project", .blocked, active: 10)
        project.coordinatorFor = ProjectID()
        var reviewed = Self.agent("reviewed", .done, active: 40)
        reviewed.completedAt = 40
        reviewed.checkout = AgentCheckout(branch: "main", changedFiles: 1)
        let agents = [waiting, pinned, project, reviewed]
        let state = Self.observed(agents, pins: [F.ref("pinned"), F.ref("reviewed"), F.ref("offline", on: F.build)])
        let offline = F.host(F.build, "Build", .disconnected, agents: [Self.agent("offline", .blocked, active: 1)])
        let model = FleetModel(hosts: Self.hosts(agents) + [offline], digests: [:])
        #expect(model.needsYou.contains { $0.origin == .project && $0.ref == F.ref("project") })
        let queues = state.supervisionQueues(model)
        #expect(queues.needingYou == [F.ref("pinned"), F.ref("waiting"), F.ref("reviewed")])
        #expect(queues.review == [F.ref("reviewed")])
        var seen = state
        seen.markSeen([F.ref("reviewed")])
        #expect(seen.supervisionQueues(model).review.isEmpty)
    }

    /// A thread whose harness stopped says so in lists and search, in the Mac list's word.
    @Test func aStoppedHarnessReadsStoppedInListsAndSearch() throws {
        var stopped = Self.agent("died", .idle, active: 1)
        stopped.harnessStopped = true
        let model = FleetModel(hosts: Self.hosts([stopped, Self.agent("rests", .idle, active: 2)]), digests: [:])
        let details = Dictionary(uniqueKeysWithValues: model.recents.map { ($0.ref.agent.rawValue, $0.detail) })
        #expect(details["died"]?.hasPrefix("stopped") == true && details["rests"]?.hasPrefix("idle") == true)
        let target = SearchTarget(host: F.studio, hostName: "Studio", agent: stopped.id, title: "died", status: .idle,
                                  space: nil, online: true, searchable: true, stopped: true)
        let row = try #require(CrossHostSearch.Prepared("died", targets: [target], hosts: []).results(outcomes: [:]).sections.first?.rows.first)
        #expect(row.detail.map(\.text).joined() == "stopped")
    }

    /// A failed turn stays on the glance surfaces until it was seen: opened here, or on another device.
    @Test func aFailureIsSeenByOpeningItsThreadOrFromAnotherDevice() {
        var failed = Self.agent("failed", .done, active: 1_000)
        failed.completedAt = 1_000
        failed.seenCompletedAt = nil
        var state = Self.observed([failed])
        #expect(!state.failureSeen(F.ref("failed")))
        state.select(F.ref("failed"))
        state.select(nil)
        #expect(state.failureSeen(F.ref("failed")), "read, and left for Home")

        var crashed = failed
        crashed.lastActiveAt = 2_000
        state.reconcile(Self.hosts([crashed]), sessions: [F.studio: Self.session])
        #expect(!state.failureSeen(F.ref("failed")), "it failed again after it was left")
        state.select(F.ref("failed"))
        state.select(nil)
        #expect(state.failureSeen(F.ref("failed")), "that failure was read too")

        // A failed start moves the thread at the send, which may be read before the failure lands.
        crashed.lastFailure = "pi couldn't start"
        state.reconcile(Self.hosts([crashed]), sessions: [F.studio: Self.session])
        #expect(!state.failureSeen(F.ref("failed")))

        var elsewhere = failed
        elsewhere.status = .idle
        elsewhere.seenCompletedAt = 1_000
        var relaunched = FleetSidebarState()
        relaunched.reconcile(Self.hosts([elsewhere]), sessions: [F.studio: Self.session])
        #expect(relaunched.failureSeen(F.ref("failed")))

        elsewhere.lastActiveAt = 2_000
        relaunched.reconcile(Self.hosts([elsewhere]), sessions: [F.studio: Self.session])
        #expect(!relaunched.failureSeen(F.ref("failed")), "it moved since, as a crash does")
    }

    // MARK: Groups

    /// Starting sits under Working, says so and isn't counted as running; a start that failed asks for the person.
    @Test func aStartingThreadIsUnderWorkingUncountedAndAFailedStartNeedsYou() throws {
        var starting = Self.agent("starting", .working, active: 3)
        starting.startPhase = .starting
        var stuck = Self.agent("stuck", .idle, active: 2)
        stuck.startPhase = .cantStart
        let agents = [starting, stuck, Self.agent("runs", .working, active: 1)]
        let model = FleetModel(hosts: Self.hosts(agents), digests: [:])
        #expect(model.runningCount == 1 && Self.refs(model.running) == ["runs"] && Self.refs(model.starting) == ["starting"])
        #expect(model.starting.first?.detail.hasPrefix("starting") == true)
        #expect(model.needsYou.map(\.ref) == [F.ref("stuck")] && model.needsYou.first?.reason == "can't start")
        let groups = Self.groups(Self.observed(agents), Self.hosts(agents))
        #expect(Set(Self.refs(groups.working)) == ["starting", "runs"])
        #expect(groups.needsYou.map(\.ref) == [F.ref("stuck")])

        // On a Mac that went away nothing is starting.
        let away = FleetModel(hosts: Self.hosts(agents, phase: .disconnected), digests: [:])
        #expect(away.starting.isEmpty && away.recents.allSatisfy { !$0.starting })

        // A space with only a starting thread is not named among running spaces in hostSummary.
        let spaceA = Space(id: SpaceID(rawValue: "s-a"), name: "alpha", path: "/a")
        let spaceB = Space(id: SpaceID(rawValue: "s-b"), name: "beta", path: "/b")
        var runA = Agent(id: AgentID(rawValue: "ra"), name: "ra", spaceID: spaceA.id, tabID: TabID(rawValue: "ta"), status: .working, nameIsFinal: true)
        runA.lastActiveAt = 2
        var startB = Agent(id: AgentID(rawValue: "sb"), name: "sb", spaceID: spaceB.id, tabID: TabID(rawValue: "tb"), status: .working, nameIsFinal: true)
        startB.startPhase = .starting
        startB.lastActiveAt = 1
        let summaryHost = FleetHost(id: F.studio, name: "Studio", address: "studio.local", port: 7433, phase: .connected,
                                    state: ShepherdState(spaces: [spaceA, spaceB], agents: [runA, startB]))
        let summaryModel = FleetModel(hosts: [summaryHost], digests: [:])
        #expect(summaryModel.hosts.first?.summary == "1 thread running · alpha")
    }

    /// A watcher's run that is still starting says "starting", never "running" (its run group rolls up quiet, not running).
    @Test func aStartingAutomationSaysStartingNotRunning() throws {
        var starting = F.agent("run", .working, space: F.hidden)
        starting.startPhase = .starting
        let automation = Automation(id: AutomationID(rawValue: "a1"), name: "Nightly", prompt: "watch CI", cwd: "/src/Shepherd",
                                    agentID: starting.id)
        let model = FleetModel(hosts: [F.host(F.studio, "Studio", agents: [starting], automations: [automation])], digests: [:])
        #expect(try #require(model.automations.first).stateWord == "starting")
        var running = starting
        running.startPhase = nil
        let live = FleetModel(hosts: [F.host(F.studio, "Studio", agents: [running], automations: [automation])], digests: [:])
        #expect(try #require(live.automations.first).stateWord == "running")
    }

    @Test func theBadgeCountsAPinnedThreadThatAsks() {
        let agents = [Self.agent("ask", .blocked), Self.agent("pinned", .blocked), Self.agent("calm", .idle)]
        let state = Self.observed(agents, pins: [F.ref("pinned"), F.ref("calm")])
        let groups = Self.groups(state, Self.hosts(agents))
        #expect(groups.needsYou.map(\.ref) == [F.ref("ask")], "pinning wins: its row stays in Pinned")
        #expect(groups.waitingCount == 2)
    }

    @Test func everyThreadIsInExactlyOneGroup() {
        let agents = [Self.agent("ask", .blocked), Self.agent("run", .working), Self.agent("fin", .done, active: 5),
                      Self.agent("calm", .idle), Self.agent("pinned", .working)]
        let state = Self.observed(agents, pins: [F.ref("pinned")])
        let groups = Self.groups(state, Self.hosts(agents))
        #expect(groups.needsYou.map(\.ref) == [F.ref("ask")])
        #expect(Self.refs(groups.working) == ["run"])
        #expect(Self.refs(groups.done) == ["fin"])
        #expect(groups.pinned.map(\.ref) == [F.ref("pinned")])
        #expect(Self.refs(groups.recents) == ["calm"])
        let all = groups.needsYou.map(\.ref) + groups.working.map(\.ref) + groups.done.map(\.ref) + groups.pinned.map(\.ref)
            + groups.recents.map(\.ref)
        #expect(Set(all).count == agents.count && all.count == agents.count)
    }

    @Test func aPinnedThreadStaysPinnedWhateverItsStateAndKeepsItsReason() throws {
        for status in AgentStatus.allCases {
            let agents = [Self.agent("p", status)]
            let groups = Self.groups(Self.observed(agents, pins: [F.ref("p")]), Self.hosts(agents))
            #expect(groups.pinned.map(\.ref) == [F.ref("p")], "\(status)")
            #expect(groups.needsYou.isEmpty && groups.working.isEmpty && groups.done.isEmpty && groups.recents.isEmpty, "\(status)")
            if status == .blocked {
                guard case .attention(let item) = try #require(groups.pinned.first) else { Issue.record("blocked pin lost its question"); continue }
                #expect(item.reason == "needs you")
            }
        }
    }

    @Test func pinsKeepTheOrderTheyWerePinnedIn() {
        var state = FleetSidebarState()
        for id in ["c", "a", "b"] { state.pin(F.ref(id)) }
        state.pin(F.ref("c"))
        #expect(state.pins == [F.ref("c"), F.ref("a"), F.ref("b")], "pinning again moves nothing")
        state.unpin(F.ref("c"))
        state.pin(F.ref("c"))
        #expect(state.pins == [F.ref("a"), F.ref("b"), F.ref("c")], "unpin then pin goes last, as on the Mac")
        let agents = ["a", "b", "c"].map { Self.agent($0, .idle) }
        #expect(Self.groups(state, Self.hosts(agents)).pinned.map(\.ref) == state.pins)
    }

    @Test func automationRunsAndDesignsAreNeverThreadGroupsOrPinnable() {
        let run = Self.agent("run", .working)
        let automation = Automation(id: AutomationID(rawValue: "a1"), name: "Nightly", prompt: "p", cwd: "/src", agentID: run.id)
        let state = Self.observed([run], pins: [F.ref("run")])
        let groups = Self.groups(state, Self.hosts([run], automations: [automation]))
        #expect(groups.working.isEmpty && groups.pinned.isEmpty && groups.recents.isEmpty)
        let abilities = FleetThreadAbilities(agent: run, state: ShepherdState(agents: [run], automations: [automation]),
                                             connected: true, capabilities: Set(RemoteProtocol.capabilities))
        #expect(!abilities.pin && abilities.moveSpaces.isEmpty)
    }

    // MARK: Done

    @Test func doneIsACompletionThisDeviceSawNotJustADoneStatus() {
        let agents = [Self.agent("fin", .done, active: 9)]
        var fresh = FleetSidebarState()
        fresh.reconcile(Self.hosts(agents), sessions: [F.studio: Self.session])
        #expect(Self.refs(Self.groups(fresh, Self.hosts(agents)).done) == ["fin"], "first sight of a done thread counts once")
        // Negative control: the same done thread on the same connection is not a second completion after it was seen.
        fresh.markSeen([F.ref("fin")])
        fresh.reconcile(Self.hosts(agents), sessions: [F.studio: Self.session])
        #expect(Self.groups(fresh, Self.hosts(agents)).done.isEmpty)
        #expect(Self.refs(Self.groups(fresh, Self.hosts(agents)).recents) == ["fin"])
    }

    @Test func openingAnotherThreadMarksTheOneReadSeenAndALaterTurnBringsItBack() {
        var agents = [Self.agent("a", .done, active: 1), Self.agent("b", .done, active: 2)]
        var state = Self.observed(agents)
        state.select(F.ref("a"))
        #expect(Set(Self.refs(Self.groups(state, Self.hosts(agents)).done)) == ["a", "b"], "reading keeps it in Done")
        state.select(nil)
        state.select(F.ref("a"))
        #expect(Self.refs(Self.groups(state, Self.hosts(agents)).done).contains("a"), "a page or the same thread changes nothing")
        state.select(F.ref("b"))
        #expect(Self.refs(Self.groups(state, Self.hosts(agents)).done) == ["b"])
        #expect(Self.refs(Self.groups(state, Self.hosts(agents)).recents) == ["a"])
        agents[0].status = .working
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.session])
        agents[0].status = .done
        agents[0].lastActiveAt = 3
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.session])
        #expect(Set(Self.refs(Self.groups(state, Self.hosts(agents)).done)) == ["a", "b"], "a new completion is unseen")
    }

    /// A host that keeps what was seen decides Done for every device: another device's opening clears it here, a later
    /// completion brings it back, and opening it here reports the host's completion to tell it.
    @Test func aHostsSeenCompletionDecidesDoneOnEveryDevice() {
        var agents = [Self.agent("a", .done, active: 1), Self.agent("b", .done, active: 2)]
        agents[0].completedAt = 1_000
        agents[1].completedAt = 2_000
        var state = Self.observed(agents)
        #expect(Set(Self.refs(Self.groups(state, Self.hosts(agents)).done)) == ["a", "b"])

        agents[0].seenCompletedAt = 1_000
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.session])
        #expect(Self.refs(Self.groups(state, Self.hosts(agents)).done) == ["b"], "opened on another device")
        #expect(Self.refs(Self.groups(state, Self.hosts(agents)).recents) == ["a"])

        agents[0].completedAt = 3_000
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.session])
        #expect(Set(Self.refs(Self.groups(state, Self.hosts(agents)).done)) == ["a", "b"], "a later completion is unseen")

        #expect(state.select(F.ref("b")).isEmpty)
        let marks = state.select(F.ref("a"))
        #expect(marks.map(\.0) == [F.ref("b")] && marks.map(\.1) == [2_000], "leaving b tells its host which completion")
        #expect(state.markSeen([F.ref("a")]).map(\.1) == [3_000])
        // Negative control: an older host's thread is this device's alone; nothing to tell.
        var older = Self.observed([Self.agent("old", .done, active: 1)])
        #expect(older.markSeen([F.ref("old")]).isEmpty)
    }

    @Test func aSeenMarkIsOwedToItsHostUntilTheHostSaysSeen() {
        var agents = [Self.agent("a", .done, active: 1)]
        agents[0].completedAt = 1_000
        var state = Self.observed(agents)
        #expect(state.unreportedMarks(host: F.studio).isEmpty, "nothing seen yet")
        state.markSeen([F.ref("a")])
        #expect(state.unreportedMarks(host: F.studio).map(\.0) == [F.ref("a")])
        #expect(state.unreportedMarks(host: F.studio).map(\.1) == [1_000])
        #expect(state.unreportedMarks(host: F.build).isEmpty)
        agents[0].seenCompletedAt = 1_000
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.next])
        #expect(state.unreportedMarks(host: F.studio).isEmpty)
    }

    @Test func anUndoneMoveGivesTheThreadItsPinBack() {
        let first = Self.agent("first", .idle), moving = Self.agent("moving", .idle)
        var state = FleetSidebarState(pins: [F.ref("moving"), F.ref("first")])
        state.reconcile(Self.hosts([first]), sessions: [:])
        #expect(state.pins == [F.ref("first")])
        state.reconcile(Self.hosts([first, moving]), sessions: [:])
        #expect(state.pins == [F.ref("moving"), F.ref("first")])
    }

    @Test func aMovedThreadKeepsItsPinAndItsPlace() {
        func hosts(studio: [Agent], build: [Agent]) -> [FleetHost] {
            [F.host(F.studio, "Studio", .connected, agents: studio), F.host(F.build, "Build", .connected, agents: build)]
        }
        let first = Self.agent("first", .idle), moving = Self.agent("moving", .idle), last = Self.agent("last", .idle)
        var state = FleetSidebarState(pins: [F.ref("first"), F.ref("moving"), F.ref("last")])
        state.reconcile(hosts(studio: [first, moving, last], build: []), sessions: [:])
        state.reconcile(hosts(studio: [first, last], build: []), sessions: [:])
        #expect(state.pins == [F.ref("first"), F.ref("last")])
        var arrived = moving
        arrived.movedFrom = MovedFrom(hostID: F.studio, hostName: "Studio", at: 1, moveID: UUID())
        state.reconcile(hosts(studio: [first, last], build: [arrived]), sessions: [:])
        #expect(state.pins == [F.ref("first"), F.ref("moving", on: F.build), F.ref("last")])
    }

    @Test func markAllSeenClearsDoneWithoutTouchingOtherGroups() {
        let agents = [Self.agent("a", .done, active: 1), Self.agent("r", .working)]
        var state = Self.observed(agents)
        state.markSeen([F.ref("a")])
        let groups = Self.groups(state, Self.hosts(agents))
        #expect(groups.done.isEmpty)
        #expect(Self.refs(groups.working) == ["r"])
    }

    @Test func activityOnReconnectIsNotProofOfACompletion() {
        var agents = [Self.agent("a", .done, active: 1)]
        var state = Self.observed(agents)
        state.markSeen([F.ref("a")])
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.next])
        #expect(Self.groups(state, Self.hosts(agents)).done.isEmpty, "the same stamp on a new connection is not a completion")
        agents[0].lastActiveAt = 2
        state.reconcile(Self.hosts(agents), sessions: [F.studio: UUID()])
        #expect(Self.groups(state, Self.hosts(agents)).done.isEmpty, "a refused send can move activity without a completed turn")
        agents[0].status = .working
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.next])
        agents[0].status = .done
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.next])
        #expect(Self.refs(Self.groups(state, Self.hosts(agents)).done) == ["a"], "an observed completion still works")
    }

    @Test func laterActivityDoesNotReorderDone() {
        var agents = [Self.agent("a", .done, active: 1), Self.agent("b", .done, active: 2)]
        var state = Self.observed(agents)
        #expect(Self.refs(Self.groups(state, Self.hosts(agents)).done) == ["b", "a"])
        agents[0].lastActiveAt = 100
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.session])
        #expect(Self.refs(Self.groups(state, Self.hosts(agents)).done) == ["b", "a"], "activity is not completion time")
        agents[0].status = .working
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.session])
        agents[0].status = .done
        state.reconcile(Self.hosts(agents), sessions: [F.studio: Self.session])
        #expect(Self.refs(Self.groups(state, Self.hosts(agents)).done) == ["a", "b"])
    }

    @Test(arguments: ["worker", "executor", "coordinator"], AgentStatus.allCases)
    func projectAffiliationNeverCreatesOrdinaryRowsOrPins(kind: String, status: AgentStatus) throws {
        let id = ProjectID(rawValue: "22222222-2222-4222-8222-222222222222")
        var restricted = Self.agent("restricted", status, active: 10)
        switch kind {
        case "worker": restricted.projectWorkerFor = id
        case "executor": restricted.executionFor = ProjectExecutionKey(ownerID: UUID(), projectID: id, operationID: UUID())
        default: restricted.coordinatorFor = id
        }
        var host = try #require(Self.hosts([restricted, Self.agent("plain", .idle)]).first)
        host.state.projects = [Project(id: id, name: "Project")]
        var state = FleetSidebarState(pins: [F.ref("restricted")])
        state.reconcile([host], sessions: [F.studio: Self.session])
        let model = FleetModel(hosts: [host], digests: [:]), groups = state.groups(model)
        #expect(model.recents.map(\.ref) == [F.ref("plain")])
        #expect(groups.working.isEmpty && groups.done.isEmpty && groups.pinned.isEmpty)
        if status == .blocked {
            #expect(groups.needsYou.first?.origin == .project, "a genuine question still waits on the user")
        }
        let abilities = FleetThreadAbilities(agent: restricted, state: host.state, connected: true, capabilities: Set(RemoteProtocol.capabilities))
        #expect(!abilities.pin && !abilities.rename && !abilities.delete && abilities.moveSpaces.isEmpty)
        #expect(abilities.review, "read-only inspection remains available")
    }

    @Test func anOfflineHostsThreadsAreNeverWorkingOrDoneButKeepTheirPins() {
        let agents = [Self.agent("run", .working), Self.agent("fin", .done, active: 1), Self.agent("pin", .idle)]
        let state = Self.observed(agents, pins: [F.ref("pin")])
        let offline = Self.hosts(agents, phase: .failed(RemoteHostFailure(kind: .unreachable, detail: "gone")))
        var after = state
        after.reconcile(offline, sessions: [:])
        let groups = Self.groups(after, offline)
        #expect(groups.working.isEmpty && groups.done.isEmpty)
        #expect(groups.pinned.map(\.ref) == [F.ref("pin")], "a pin on an offline host stays, dimmed")
        #expect(Set(Self.refs(groups.recents)) == ["run", "fin"])
    }

    // MARK: Pins' lifetime

    @Test func aPinGoesWithItsThreadOrHostButNotWhileTheHostIsOffline() {
        var state = FleetSidebarState(pins: [F.ref("a"), F.ref("b"), F.ref("x", on: F.build)])
        let offline = Self.hosts([], phase: .failed(RemoteHostFailure(kind: .unreachable, detail: "gone")))
        state.reconcile(offline + [F.host(F.build, "Build", agents: [])], sessions: [:])
        #expect(state.pins == [F.ref("a"), F.ref("b")], "the connected host lost x; the offline host keeps its pins")
        state.reconcile(Self.hosts([Self.agent("a", .idle)]), sessions: [F.studio: Self.session])
        #expect(state.pins == [F.ref("a")], "b was deleted on its connected host")
        state.reconcile([], sessions: [:])
        #expect(state.pins.isEmpty, "a forgotten host takes its pins")
    }

    // MARK: Abilities

    @Test func theMenuOffersOnlyWhatTheHostCanDo() {
        let space2 = Space(id: SpaceID(rawValue: "s2"), name: "Other", path: "/src/Other")
        let agent = Self.agent("t", .idle)
        let state = ShepherdState(spaces: [F.space, F.hidden, space2], agents: [agent])
        let all = Set(RemoteProtocol.capabilities)
        let full = FleetThreadAbilities(agent: agent, state: state, connected: true, capabilities: all)
        func offline(_ capabilities: Set<String>) -> FleetThreadAbilities {
            FleetThreadAbilities(agent: agent, state: state, connected: false, capabilities: capabilities)
        }
        #expect(full.rename && full.autoRename && full.delete && full.pin && full.review)
        #expect(full.moveSpaces.map(\.id) == [F.space.id, space2.id], "never a hidden space")

        let older = FleetThreadAbilities(agent: agent, state: state, connected: true,
                                         capabilities: all.subtracting([RemoteProtocol.moveThreadCapability]))
        #expect(older.moveSpaces.isEmpty && older.rename)
        let unnaming = FleetThreadAbilities(agent: agent, state: state, connected: true,
                                            capabilities: all.subtracting([RemoteProtocol.agentAutoRenameCapability]))
        #expect(unnaming.rename && !unnaming.autoRename, "an older host names nothing on request")
        #expect(full.muted == false && offline(all).muted == nil, "Mute reads the host's setting, only while connected")
        #expect(FleetThreadAbilities(agent: agent, state: state, connected: true,
                                     capabilities: all.subtracting([RemoteProtocol.pushMuteCapability])).muted == nil, "an older host keeps no mutes")
        var muted = agent
        muted.pushMuted = true
        #expect(FleetThreadAbilities(agent: muted, state: state, connected: true, capabilities: all).muted == true)

        let offline = offline(all)
        #expect(!offline.rename && !offline.autoRename && !offline.delete && !offline.review && offline.moveSpaces.isEmpty)
        #expect(offline.pin, "a pin is this device's, so Unpin stays while the host is offline")

        var worktree = agent
        worktree.worktreeBranch = "agent/x"
        let tree = FleetThreadAbilities(agent: worktree, state: state, connected: true, capabilities: all)
        #expect(tree.delete && tree.moveSpaces.isEmpty, "worktree threads delete and never move")

        var remoteLead = agent
        var lead = OrchestratorLead()
        let workID = try! lead.add(.init(title: "Remote", brief: "go", spaceID: F.space.id), at: Date())
        let claimed = lead.claimRemote(workID, remote: OrchestratorRemote(dispatchID: UUID(), hostID: UUID(),
                                       name: "Mac mini", repoKey: "acme/web", commit: "abc"),
                                       model: "stub/model-a", thinking: .off, at: Date())
        #expect(claimed)
        remoteLead.orchestrator = lead
        let leadState = ShepherdState(spaces: [F.space, F.hidden, space2], agents: [remoteLead])
        let unverified = FleetThreadAbilities(agent: remoteLead, state: leadState, connected: true, capabilities: all)
        #expect(!unverified.rename && !unverified.autoRename && unverified.muted == nil
                && !unverified.delete && unverified.moveSpaces.isEmpty && !unverified.moveToMac,
                "remote-bearing lead controls stay disabled until assignment access is verified")
        let verified = FleetThreadAbilities(agent: remoteLead, state: leadState, connected: true, capabilities: all,
                                            assignmentControlAllowed: true)
        #expect(verified.rename && verified.autoRename && verified.muted == false
                && verified.delete && !verified.moveSpaces.isEmpty && verified.moveToMac)
    }
}
