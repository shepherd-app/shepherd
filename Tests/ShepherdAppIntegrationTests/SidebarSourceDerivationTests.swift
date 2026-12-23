import Foundation
import Observation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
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

    /// A working child reports often (turns, tokens, its last activity); the sidebar reads only whether it is at work.
    @Test func aChildsProgressDerivesNothingAndItsFinishOrPauseDerivesOnce() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("one", path: app.dir.appendingPathComponent("one").path)
        let fixtures = (0..<3).map { Fixture.agent("agent-\($0)", in: space, order: $0) }
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: fixtures))
        let parent = fixtures[1].agent.id

        var child = ChildRun(runID: "run", label: "worker", state: "running")
        vm.applyAgentChildren(parent, [child])
        func read() {
            _ = vm.sidebarSource
            _ = vm.sidebarLists
            _ = vm.sidebarTree
        }
        read()
        let settled = vm.sidebarLocalPresentation.derivations

        let changes = Locked(0)
        func watch() {
            withObservationTracking { _ = vm.sidebarSource } onChange: { changes.withValue { $0 += 1 } }
        }
        watch()
        for report in 1...10 {
            child.turns = report
            child.toolCalls = report * 2
            child.tokens = report * 100
            child.lastActivity = ChildActivity(tool: "bash", preview: "step \(report)", at: Double(report))
            vm.applyAgentChildren(parent, [child])
            read()
        }
        #expect(vm.sidebarLocalPresentation.derivations == settled, "progress copies no agent list")
        #expect(changes.current == 0, "and redraws no sidebar reader")
        #expect(vm.children(of: parent) == [child], "the tray still has the newest row")

        child.paused = true
        vm.applyAgentChildren(parent, [child])
        read()
        #expect(changes.current == 1)
        #expect(vm.sidebarLocalPresentation.derivations == settled + 1)
        #expect(vm.sidebarLists.working.isEmpty)

        child.paused = nil
        vm.applyAgentChildren(parent, [child])
        read()
        #expect(vm.sidebarLists.working.map(\.title) == ["agent-1"])
        child.state = "complete"
        vm.applyAgentChildren(parent, [child])
        read()
        #expect(vm.sidebarLocalPresentation.derivations == settled + 3)
        #expect(vm.sidebarLists.working.isEmpty)
    }

    /// A connected host's progress pushes run no projection; a child starting or finishing runs one.
    @Test func aHostsChildProgressRunsNoProjection() async throws {
        let local = try AppHarness(), remote = try RemoteHostHarness()
        defer { local.stop(); remote.stop() }
        let space = Fixture.space(path: remote.host.dir.path)
        let fixture = Fixture.agent("parent", in: space)
        try await remote.host.server.putState(Fixture.state(spaces: [space], agents: [fixture]))
        let ownSpace = Fixture.space("own", path: local.dir.path)
        let own = Fixture.agent("own", in: ownSpace)
        let vm = try await local.start(with: Fixture.state(spaces: [ownSpace], agents: [own]))
        let connection = try await remote.connect(local.remoteHosts)
        // This Mac's own host projects too: a round trip to each, then the queued workspaces, so nothing either sent
        // as they connected is counted. The remote has no app to answer `.children`; its server answers `.terminals`.
        let ownHost = try #require(vm.localHost), ownServer = local.server
        _ = try await local.remoteHosts.agentQuery(RemoteAgentRef(hostID: connection.id, agentID: fixture.agent.id), query: .terminals)
        _ = try await local.remoteHosts.agentQuery(RemoteAgentRef(hostID: ownHost.id, agentID: own.agent.id), query: .children)
        try await eventuallyOnMain("the app to take both hosts' workspaces") {
            connection.queuedStateEvents == 0 && ownHost.queuedStateEvents == 0 && vm.state == ownServer.state
        }

        let projections = Locked(0)
        let projection = local.remoteHosts.onProjectionChanged
        local.remoteHosts.onProjectionChanged = {
            projections.withValue { $0 += 1 }
            projection?()
        }
        var child = ChildRun(runID: "run", label: "worker", state: "running")
        func publish() async throws {
            let expected = child
            remote.host.publishChildren(fixture.agent.id, [expected])
            try await eventuallyOnMain("the host's rows") { connection.children[fixture.agent.id] == [expected] }
        }

        try await publish()
        #expect(projections.current == 1)
        #expect(vm.sidebarLists.working.map(\.title) == ["parent"])
        for report in 1...3 {
            child.turns = report
            child.tokens = report * 100
            try await publish()
        }
        #expect(projections.current == 1, "progress changes no row")
        child.state = "complete"
        try await publish()
        #expect(projections.current == 2)
        #expect(vm.sidebarLists.working.isEmpty)
    }
}
