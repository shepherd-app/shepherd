import AppKit
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport
import ShepherdUI
import SwiftUI
import Synchronization
import Testing
@testable import ShepherdApp
@testable import ShepherdSidebar

@Suite("Sidebar activity flow", .mainActorExclusive)
@MainActor
struct SidebarActivityFlowTests {
    @Test func readingDoneKeepsItUntilAnotherThreadAndMarkAllSeenClearsEvenSelectedDone() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let first = Fixture.agent("first", in: space, status: .done)
        let second = Fixture.agent("second", in: space, order: 1, status: .done)
        let idle = Fixture.agent("idle", in: space, order: 2)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [first, second, idle]))
        vm.selectAgent(first.agent.id)
        let before = vm.sidebarLists.done.map(\.id)
        vm.selectAgent(first.agent.id)
        #expect(vm.sidebarLists.done.map(\.id) == before)
        vm.openDestination(.newThread)
        #expect(vm.sidebarLists.done.map(\.id) == before, "pages do not end reading")
        vm.selectAgent(first.agent.id)
        #expect(vm.sidebarLists.done.map(\.id) == before)
        vm.selectAgent(second.agent.id)
        #expect(vm.sidebarLists.done.map(\.id) == [.local(second.agent.id)])
        #expect(vm.sidebarLists.recents.contains { $0.id == .local(first.agent.id) })
        vm.markAllSidebarDoneSeen()
        #expect(vm.sidebarLists.done.isEmpty, "Mark all seen explicitly clears the selected row too")
        #expect(vm.selectedAgentID == second.agent.id)
        var next = vm.state
        let index = try #require(next.agents.firstIndex { $0.id == first.agent.id })
        next.agents[index].status = .working
        vm.adopt(next)
        next.agents[index].status = .done
        vm.adopt(next)
        #expect(vm.sidebarLists.done.map(\.id) == [.local(first.agent.id)])
        vm.selectAgent(idle.agent.id)
        #expect(vm.sidebarLists.done.map(\.id) == [.local(first.agent.id)], "only the completion actually read gets marked")
        vm.selectAgent(first.agent.id)
        vm.openDestination(.automations)
        next.agents[index].status = .working
        vm.adopt(next)
        next.agents[index].status = .done
        vm.adopt(next)
        vm.selectAgent(idle.agent.id)
        #expect(vm.sidebarLists.done.map(\.id) == [.local(first.agent.id)], "a new completion covered by a page was not read")
        vm.selectAgent(first.agent.id)
        vm.selectAgent(idle.agent.id)
        #expect(vm.sidebarLists.done.isEmpty)
    }

    @Test func actualStatusCallbackAndAdoptionCountOneCompletionAndRefusedSendDoesNotResurrectIt() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let live = try await app.liveAgent("worker", in: space)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [live]))
        let ready = try await app.readyThread(live.agent.id)
        let reporter = try ExtensionClient(path: app.scratch.socketPath)
        try reporter.send(.setAgentStatus(agentID: live.agent.id, status: .working))
        try await eventuallyOnMain("working") { !vm.sidebarLists.working.isEmpty }
        try reporter.send(.setAgentStatus(agentID: live.agent.id, status: .done))
        try await eventuallyOnMain("done") { !vm.sidebarLists.done.isEmpty }
        let completion = try #require(vm.sidebarLists.done.first?.completion)
        vm.markAllSidebarDoneSeen()
        let reply = try await app.server.nativeThread(agentID: live.agent.id, request: .send(
            expectedSessionID: "stale", generation: ready.generation, operationID: UUID(), text: "do not run", delivery: .followUp))
        guard case .failure = reply else { Issue.record("A stale send must be refused"); return }
        try reporter.send(.setAgentStatus(agentID: live.agent.id, status: .done))
        try await eventuallyOnMain("refused-send activity adopted") { vm.state == app.server.state }
        #expect(vm.sidebarLists.done.isEmpty)
        #expect(vm.sidebarLists.recents.first?.completion == completion)
    }

    @Test func disclosureStateSurvivesViewModelRelaunchAndSelectionRevealsItsGroup() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let idle = Fixture.agent("idle", in: space)
        let done = Fixture.agent("done", in: space, order: 1, status: .done)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [idle, done]))
        for section in SidebarActivitySection.allCases { vm.toggleActivitySection(section) }
        #expect(vm.sidebarWalkRows.isEmpty)
        #expect(vm.sidebarShortcutRows.isEmpty)
        let relaunched = ShepherdViewModel(pi: app.server.pi, settings: app.settings, keybindings: app.keybindings, themeManager: app.themeManager,
            remoteHosts: app.remoteHosts, sidebarDefaults: app.defaults, themeInstaller: { _ in })
        #expect(relaunched.collapsedActivitySections == Set(SidebarActivitySection.allCases))
        vm.selectAgent(done.agent.id)
        #expect(!vm.collapsedActivitySections.contains(.done))
        #expect(vm.collapsedActivitySections.contains(.working) && vm.collapsedActivitySections.contains(.recents))
        #expect(vm.sidebarWalkRows.map(\.id) == [.local(done.agent.id)])
    }

    /// The order is this Mac app's own: a relaunch reads it back, ⌘1–9 follow it, and a saved order that names Needs you can't lower it.
    @Test func theSectionOrderSurvivesARelaunchAndResets() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [
            Fixture.agent("idle", in: space), Fixture.agent("done", in: space, order: 1, status: .done),
        ]))
        func relaunched() -> ShepherdViewModel {
            ShepherdViewModel(pi: app.server.pi, settings: app.settings, keybindings: app.keybindings, themeManager: app.themeManager,
                              remoteHosts: app.remoteHosts, sidebarDefaults: app.defaults, themeInstaller: { _ in })
        }
        #expect(vm.sidebarShortcutRows.map(\.title) == ["done", "idle"])
        vm.moveSidebarSection(.recents, to: .before(.done))
        #expect(vm.sidebarShortcutRows.map(\.title) == ["idle", "done"])
        #expect(vm.sidebarActivityItems.shownSections == [.recents, .done])
        #expect(relaunched().sidebarSectionOrder == vm.sidebarSectionOrder)
        vm.resetSidebarSectionOrder()
        #expect(app.defaults.object(forKey: ShepherdViewModel.sidebarSectionOrderKey) == nil)
        // Another build's order: it names Needs you and a section this one doesn't know.
        let recentsFirst = ["recents", "needsYou", "later"] + SidebarSectionOrder.standard.map(\.rawValue).filter { $0 != "recents" }
        app.defaults.set(recentsFirst, forKey: ShepherdViewModel.sidebarSectionOrderKey)
        #expect(relaunched().sidebarLists.sections.prefix(2).map(\.section) == [.needsYou, .recents])
    }

    @Test func deletingASpaceBehindAPageKeepsThePageAndDoesNotReadTheFallbackThread() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let firstSpace = Fixture.space("first", path: app.dir.appendingPathComponent("first").path)
        let secondSpace = Fixture.space("second", path: app.dir.appendingPathComponent("second").path)
        var first = Fixture.agent("first", in: firstSpace)
        var second = Fixture.agent("second", in: secondSpace, status: .done)
        // Launch on the idle thread, so the fallback completion has never been read.
        first.agent.lastActiveAt = 2000
        second.agent.lastActiveAt = 1000
        let vm = try await app.start(with: Fixture.state(spaces: [firstSpace, secondSpace], agents: [first, second]))
        vm.selectAgent(first.agent.id)
        vm.openDestination(.automations)
        #expect(vm.sidebarLists.done.map(\.id) == [.local(second.agent.id)])
        vm.deleteSpace(firstSpace.id)
        #expect(vm.shownDestination == .automations)
        #expect(vm.selectedAgentID == second.agent.id)
        #expect(vm.sidebarLists.done.map(\.id) == [.local(second.agent.id)])
        await app.settle()
    }

    @Test func remoteDoneKeepsItsPlaceAcrossPagesThenMovesWhenALocalThreadOpens() async throws {
        let app = try AppHarness(), remote = try RemoteHostHarness()
        defer { app.stop(); remote.stop() }
        let localSpace = Fixture.space("local", path: app.dir.path)
        let local = Fixture.agent("local", in: localSpace)
        let vm = try await app.start(with: Fixture.state(spaces: [localSpace], agents: [local]))
        let space = Fixture.space("remote", path: remote.host.dir.path)
        let done = Fixture.agent("remote done", in: space, status: .done)
        try await remote.host.server.putState(Fixture.state(spaces: [space], agents: [done]))
        let connection = try await remote.connect(app.remoteHosts)
        let id = SidebarRowID.remote(.init(hostID: connection.id, agentID: done.agent.id))
        try await eventuallyOnMain("remote Done") { vm.sidebarLists.done.map(\.id) == [id] }
        vm.selectSidebarRow(id)
        vm.openDestination(.automations)
        #expect(vm.sidebarLists.done.map(\.id) == [id])
        vm.selectSidebarRow(id)
        #expect(vm.sidebarLists.done.map(\.id) == [id])
        vm.selectAgent(local.agent.id)
        #expect(vm.sidebarLists.done.isEmpty)
        #expect(vm.sidebarLists.recents.contains { $0.id == id })
        vm.selectSidebarRow(id)
        #expect(vm.sidebarLists.done.isEmpty, "a previously seen remote turn stays seen")
    }

    /// Leaving a finished thread tells its host which completion was seen (here the in-process server), so every other
    /// device drops it from Done; a thread still being read is not marked.
    @Test func leavingAFinishedThreadTellsTheHostItWasSeen() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let finished = try await app.liveAgent("finished", in: space)
        let other = Fixture.agent("other", in: space, order: 1)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [finished, other]))
        _ = try await app.readyThread(finished.agent.id)
        let publisher = try ExtensionClient(path: app.scratch.socketPath)
        try publisher.send(.setAgentStatus(agentID: finished.agent.id, status: .done))
        try await eventuallyOnMain("the completed turn") { vm.sidebarLists.done.map(\.id) == [.local(finished.agent.id)] }
        let host = { app.server.state.agents.first { $0.id == finished.agent.id } }
        vm.selectAgent(finished.agent.id)
        #expect(host()?.completionSeen == false, "reading it marks nothing yet")
        vm.selectAgent(other.agent.id)
        try await eventuallyOnMain("the host to keep it seen") { host()?.completionSeen == true }
        #expect(vm.sidebarLists.done.isEmpty)
    }

    /// A mark made while the host was away never reached it: its next connection sends it.
    @Test func aHostThatComesBackIsToldWhatWasSeenWhileItWasAway() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        var finished = Fixture.agent("finished", in: space, status: .done)
        finished.agent.completedAt = 1_700
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [finished]))
        let host = try #require(vm.localHost)
        // What marking it seen records here when the send fails.
        vm.sidebarSeenCompletions[.local(finished.agent.id)] = 1_700

        vm.remoteHosts.onHostConnected?(host.id)

        try await eventuallyOnMain("the host to keep it seen") {
            app.server.state.agents.first { $0.id == finished.agent.id }?.completionSeen == true
        }
    }

    @Test func publishedChildrenKeepADoneParentWorkingUntilTheLastChildSettlesWithoutChangingItsTurnStatus() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let parent = try await app.liveAgent("parent", in: space)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [parent]))
        _ = try await app.readyThread(parent.agent.id)
        let publisher = try ExtensionClient(path: app.scratch.socketPath)
        try publisher.send(.setAgentStatus(agentID: parent.agent.id, status: .done))
        try await eventuallyOnMain("the parent's completed turn") { vm.sidebarLists.done.count == 1 }
        let first = try #require(vm.sidebarLists.done.first?.completion)
        vm.markAllSidebarDoneSeen()
        let children = [ChildRun(runID: "first", label: "worker", state: "running"),
                        ChildRun(runID: "second", label: "reviewer", state: "running")]
        try publisher.send(.setAgentChildren(agentID: parent.agent.id, children: children))
        try await eventuallyOnMain("child work to put the parent in Working") { vm.sidebarLists.working.map(\.id) == [.local(parent.agent.id)] }
        #expect(vm.state.agents.first?.status == .done && app.server.state.agents.first?.status == .done)
        #expect(vm.sidebarLists.done.isEmpty && vm.sidebarLists.working.first?.completion == nil)
        #expect(vm.sidebarTree.projects.first?.rollup == .running)
        #expect(vm.sidebarCompletions.records[.local(parent.agent.id)]?.finished == false)
        var finished = children
        finished[0].state = "complete"
        try publisher.send(.setAgentChildren(agentID: parent.agent.id, children: finished))
        try await eventuallyOnMain("the first child to finish") { vm.children(of: parent.agent.id).first?.state == "complete" }
        #expect(vm.sidebarLists.working.count == 1 && vm.sidebarLists.done.isEmpty)
        finished[1].state = "failed"
        try publisher.send(.setAgentChildren(agentID: parent.agent.id, children: finished))
        try await eventuallyOnMain("the last child to finish and produce unseen Done") { vm.sidebarLists.done.count == 1 }
        let completion = try #require(vm.sidebarLists.done.first?.completion)
        #expect(completion != first)
        #expect(vm.sidebarTree.projects.first?.rollup == .quiet)
        #expect(vm.state.agents.first?.status == .done && app.server.state.agents.first?.status == .done)
        vm.applyAgentChildren(parent.agent.id, finished)
        #expect(vm.sidebarLists.done.first?.completion == completion, "a repeated publish is not another completion")
        vm.applyAgentChildren(parent.agent.id, [children[0]])
        #expect(vm.sidebarLists.working.count == 1)
        vm.childRuns.clear(agent: parent.agent.id)
        #expect(vm.sidebarLists.done.count == 1, "cleared child display state cannot strand the parent in Working")
    }

    @Test func remoteChildRefreshKeepsADoneParentWorkingAndThenCreatesAnUnseenCompletion() async throws {
        let app = try AppHarness(), remote = try RemoteHostHarness()
        defer { app.stop(); remote.stop() }
        let space = Fixture.space("remote", path: remote.host.dir.path)
        let parent = Fixture.agent("remote parent", in: space, status: .done)
        let hostVM = try await remote.host.start(with: Fixture.state(spaces: [space], agents: [parent]))
        let child = ChildRun(runID: "child", label: "worker", state: "running")
        remote.host.publishChildren(parent.agent.id, [child])
        let vm = try await app.start()
        let connection = try await remote.connect(app.remoteHosts)
        let id = SidebarRowID.remote(.init(hostID: connection.id, agentID: parent.agent.id))
        try await eventuallyOnMain("remote child work to reach Working") { vm.sidebarLists.working.map(\.id) == [id] }
        #expect(vm.sidebarLists.done.isEmpty)
        #expect(vm.sidebarLists.working.first?.accessory == .tag(connection.config.name))
        #expect(vm.sidebarTree.projects.first?.rollup == .running)
        #expect(connection.state.agents.first?.status == .done && hostVM.state.agents.first?.status == .done)
        remote.host.publishChildren(parent.agent.id, [ChildRun(runID: "child", label: "worker", state: "complete")])
        try await eventuallyOnMain("remote child completion") { vm.sidebarLists.done.map(\.id) == [id] }
        let first = try #require(vm.sidebarLists.done.first?.completion)
        vm.markAllSidebarDoneSeen()
        remote.host.publishChildren(parent.agent.id, [child])
        try await eventuallyOnMain("remote child work to resume") { vm.sidebarLists.working.map(\.id) == [id] }
        remote.host.publishChildren(parent.agent.id, [])
        try await eventuallyOnMain("remote removal to create another unseen completion") { vm.sidebarLists.done.map(\.id) == [id] }
        #expect(vm.sidebarLists.done.first?.completion != first)
        remote.host.server.stopRemoteListener()
        try await eventuallyOnMain("the host to disconnect") { connection.phase != .connected }
        #expect(vm.sidebarLists.working.isEmpty && vm.sidebarLists.done.isEmpty)
        #expect(vm.sidebarLists.recents.first?.id == id && vm.sidebarLists.recents.first?.offline == true)
    }

    /// A children query that fails (a busy host timing out) is not an answer: the parent stays Working,
    /// instead of finishing until the next poll brings its live children back.
    @Test func aFailedChildrenQueryKeepsLiveChildWorkInWorking() async throws {
        let app = try AppHarness(), remote = try RemoteHostHarness()
        defer { app.stop(); remote.stop() }
        let space = Fixture.space("remote", path: remote.host.dir.path)
        let parent = Fixture.agent("remote parent", in: space, status: .done)
        _ = try await remote.host.start(with: Fixture.state(spaces: [space], agents: [parent]))
        let vm = try await app.start()
        // An older host, which is asked for its rows: one that pushes them is never polled.
        remote.host.server.advertisedCapabilities.removeAll { $0 == RemoteProtocol.agentChildrenCapability }
        let connection = try await remote.connect(app.remoteHosts)
        let id = SidebarRowID.remote(.init(hostID: connection.id, agentID: parent.agent.id))
        let child = ChildRun(runID: "child", label: "worker", state: "running")
        remote.host.publishChildren(parent.agent.id, [child])
        try await eventuallyOnMain("live remote child work") { vm.sidebarLists.working.map(\.id) == [id] }

        let answer = try #require(remote.host.server.onRemoteAgentQuery)
        let failures = Mutex(0)
        remote.host.server.onRemoteAgentQuery = { agentID, query, local, completion in
            guard case .children = query else { return answer(agentID, query, local, completion) }
            failures.withLock { $0 += 1 }
            completion(.failure(RemoteCreateAgentError("timed out")))
        }
        try await eventuallyOnMain("several children polls to fail") { failures.withLock { $0 } >= 3 }
        #expect(connection.children[parent.agent.id] == [child], "a failed query keeps the last answer")
        #expect(vm.sidebarLists.working.map(\.id) == [id] && vm.sidebarLists.done.isEmpty)

        remote.host.server.onRemoteAgentQuery = answer
        remote.host.publishChildren(parent.agent.id, [ChildRun(runID: "child", label: "worker", state: "complete")])
        try await eventuallyOnMain("the real completion") { vm.sidebarLists.done.map(\.id) == [id] }
    }

    @Test(arguments: [(false, "running"), (true, "running"), (true, "complete"), (true, "removed"), (true, "deleted")])
    func disconnectingOrReconnectingDuringRemoteChildWorkDoesNotInventACompletion(disconnect: Bool, childState: String) async throws {
        let app = try AppHarness(), remote = try RemoteHostHarness()
        defer { app.stop(); remote.stop() }
        let space = Fixture.space("remote", path: remote.host.dir.path)
        let parent = Fixture.agent("remote parent", in: space, status: .done)
        let hostVM = try await remote.host.start(with: Fixture.state(spaces: [space], agents: [parent]))
        let vm = try await app.start()
        let connection = try await remote.connect(app.remoteHosts)
        let id = SidebarRowID.remote(.init(hostID: connection.id, agentID: parent.agent.id))
        try await eventuallyOnMain("the parent's initial completion") { vm.sidebarLists.done.map(\.id) == [id] }
        vm.markAllSidebarDoneSeen()
        let child = ChildRun(runID: "child", label: "worker", state: "running")
        remote.host.publishChildren(parent.agent.id, [child])
        try await eventuallyOnMain("live remote child work") { vm.sidebarLists.working.map(\.id) == [id] }
        let before = try #require(vm.sidebarCompletions.records[id])
        #expect(!before.finished)

        if disconnect {
            remote.host.server.stopRemoteListener()
            try await eventuallyOnMain("the host to disconnect") { connection.phase != .connected }
        } else {
            app.remoteHosts.reconnect(id: connection.id)
        }
        #expect(connection.children[parent.agent.id] == [child], "the last child snapshot stays cached offline")
        #expect(vm.sidebarCompletions.records[id] == before, "disconnection is not a completed turn")
        #expect(vm.sidebarLists.done.isEmpty && vm.sidebarLists.working.isEmpty)
        #expect(vm.sidebarLists.recents.first?.id == id && vm.sidebarLists.recents.first?.offline == true)

        if childState == "deleted" {
            try await remote.host.server.putState(ShepherdState(spaces: [space]))
        } else if childState != "running" {
            remote.host.publishChildren(parent.agent.id, childState == "removed" ? [] :
                [ChildRun(runID: "child", label: "worker", state: childState)])
        }
        if disconnect {
            _ = try remote.host.server.startRemoteListener(port: remote.port,
                tokenURL: remote.host.dir.appendingPathComponent("remote-token"))
            app.remoteHosts.reconnect(id: connection.id)
        }
        if childState == "deleted" {
            try await eventuallyOnMain("reconnection to prune the deleted parent's cached children") {
                connection.phase == .connected && connection.state.agents.isEmpty && connection.children.isEmpty
            }
            #expect(vm.sidebarCompletions.records[id] == nil && vm.sidebarLists.all.isEmpty)
        } else {
            if childState == "running" {
                try await eventuallyOnMain("reconnection to restore live child work") {
                    connection.phase == .connected && vm.sidebarLists.working.map(\.id) == [id]
                }
                #expect(vm.sidebarCompletions.records[id] == before, "reconnecting to the same live child is not another completion")
                remote.host.publishChildren(parent.agent.id, [ChildRun(runID: "child", label: "worker", state: "complete")])
            }
            try await eventuallyOnMain("the fresh child's actual completion") { vm.sidebarLists.done.map(\.id) == [id] }
            #expect(connection.children[parent.agent.id] == (childState == "removed" ? nil :
                [ChildRun(runID: "child", label: "worker", state: "complete")]))
            #expect(connection.state.agents.first?.status == .done && hostVM.state.agents.first?.status == .done)
            #expect(vm.sidebarLists.done.first?.completion == before.generation + 1, "only the real child completion advances the generation")
            let completed = vm.sidebarCompletions.records[id]
            app.remoteHosts.reconnect(id: connection.id)
            try await eventuallyOnMain("the settled host to reconnect") { connection.phase == .connected }
            #expect(vm.sidebarCompletions.records[id] == completed, "reconnecting after completion does not count it twice")
        }
        app.remoteHosts.removeHost(id: connection.id)
        #expect(app.remoteHosts.connections.isEmpty && connection.browserClient == nil)
        #expect(vm.sidebarCompletions.records[id] == nil && vm.sidebarLists.all.isEmpty)
    }

    @Test func toolActivityIsMeasuredAndBoundedToTenSamples() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start()
        let id = AgentID()
        for index in 0..<20 { vm.recordSidebarActivity(id, at: Date(timeIntervalSince1970: Double(index * 2))) }
        #expect(vm.agentLives[id]?.samples == Array(repeating: 0.5, count: 10))
    }

    /// Event times in sixteenths of a second, which a Date holds exactly: 62.5 ms apart is 16 a second, and a quarter
    /// second is four gaps.
    private static let toolGap = 0.0625

    @Test func aBurstOfToolFinishesPublishesAtMostEveryQuarterSecondAndEndsOnTheNewestSamples() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let worker = Fixture.agent("worker", in: space, status: .working)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [worker]))
        let id = worker.agent.id
        let live = vm.agentLive(id)
        let start = Date(timeIntervalSince1970: 0)
        vm.sidebarActivityLast[id] = start
        for index in 1...8 { vm.recordSidebarActivity(id, at: start.addingTimeInterval(Double(index) * Self.toolGap)) }
        #expect(live.samples == Array(repeating: 16, count: 5), "the first sample landed, then the fifth, a quarter second after it: \(live.samples)")
        try await eventuallyOnMain("the burst's last samples") { live.samples.count == 8 }
        #expect(live.samples == Array(repeating: 16, count: 8))
    }

    /// Agents whose held samples fall due a few milliseconds apart publish in one pass of the sidebar, as one wait
    /// ends: a pass for each would cost more than the redraws it saves.
    @Test func samplesDueAFewMillisecondsApartPublishTogether() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start()
        let ids = (0..<3).map { _ in AgentID() }
        let start = Date(timeIntervalSince1970: 0)
        for (index, id) in ids.enumerated() {
            let first = start.addingTimeInterval(Self.toolGap + Double(index) * 0.005)
            vm.sidebarActivityLast[id] = first.addingTimeInterval(-Self.toolGap)
            vm.recordSidebarActivity(id, at: first)
            vm.recordSidebarActivity(id, at: start.addingTimeInterval(0.2))
            #expect(vm.agentLive(id).samples.count == 1, "the first sample landed, the second is held")
        }
        let wake = try #require(vm.sidebarActivityFlush?.due)
        #expect(wake == start.addingTimeInterval(Self.toolGap + ActivityPacing.interval + ActivityPacing.coalescing))
        vm.flushSidebarActivity(at: wake)
        #expect(ids.map { vm.agentLive($0).samples.count } == [2, 2, 2])
        #expect(vm.sidebarActivityFlush == nil)
    }

    /// Eight working threads finishing a tool every 62.5 to 125 ms for three seconds, each at a different rate than
    /// the last (a tail of equal rates would draw the same row again): a row is drawn when its sparkline is published,
    /// not for every tool.
    @Test func toolFinishesAmongEightWorkingThreadsRedrawEachRowAtMostEveryQuarterSecond() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let workers = (0..<8).map { Fixture.agent("worker \($0)", in: space, order: $0, status: .working) }
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: workers))
        let window = OffscreenWindow(size: CGSize(width: AppLayout.sidebarDefaultWidth, height: 800), dark: true, SidebarView(vm: vm))
        defer { window.close() }
        ListPerf.settle(window)
        let ids = workers.map(\.agent.id)
        #expect(Set(vm.sidebarLists.working.map(\.id)) == Set(ids.map { SidebarRowID.local($0) }))
        let start = Date(timeIntervalSince1970: 0)
        for id in ids { vm.sidebarActivityLast[id] = start }
        var at = start
        let finishes = 32
        let rows = ListPerf.counting {
            for index in 0..<finishes {
                at = at.addingTimeInterval(Self.toolGap * Double(1 + index % 2))
                for id in ids { ListPerf.time(window) { vm.recordSidebarActivity(id, at: at) } }
            }
        }
        let span = at.timeIntervalSince(start)
        let publishes = Int(span / 0.25) + 2
        // The redesign's rows carry no sparkline (a row's trailing accessory says why it is there), so a sample draws no row at all; the
        // bound below is what an accessory that did publish with them would have to keep.
        #expect(rows["sidebar.row", default: 0] <= ids.count * publishes, "\(finishes) tool finishes in \(span) s, at most \(publishes) draws a row: \(rows)")
        try await eventuallyOnMain("every row's newest samples") { ids.allSatisfy { vm.agentLive($0).samples.count == 10 } }
    }

    @Test func aNewTurnStartsTheSparklineOverAndAGoneAgentLeavesNothingToPublish() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let worker = Fixture.agent("worker", in: space, status: .working)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [worker]))
        let id = worker.agent.id
        let live = vm.agentLive(id)
        // Event times ahead of now, so each sample after the first is held. Nothing here yields before the checks.
        let start = Date().addingTimeInterval(5)
        func finish(_ gaps: Double) { vm.recordSidebarActivity(id, at: start.addingTimeInterval(gaps * Self.toolGap)) }
        vm.sidebarActivityLast[id] = start
        finish(1)
        finish(2)
        #expect(live.samples.count == 1 && vm.sidebarActivityTail[id]?.count == 2 && vm.sidebarActivityFlush != nil)

        var next = vm.state
        let index = try #require(next.agents.firstIndex { $0.id == id })
        for status in [AgentStatus.done, .working] {
            next.agents[index].status = status
            vm.adopt(next)
        }
        #expect(live.samples.isEmpty && vm.sidebarActivityTail[id] == nil && vm.sidebarActivityFlush == nil, "a new turn drops what the last one held")
        finish(3)
        #expect(live.samples.count == 1 && vm.sidebarActivityFlush == nil, "its first sample lands at once, not behind the last turn's")

        finish(4)
        #expect(vm.sidebarActivityFlush != nil)
        next.agents.remove(at: index)
        next.tabs.removeAll { $0.id == worker.tab.id }
        vm.adopt(next)
        #expect(vm.sidebarActivityTail[id] == nil && vm.sidebarActivityFlush == nil && vm.agentLives[id] == nil, "a deleted agent keeps no wait")
    }

    /// Real mouse events on the real window: a header drags to another place, a click still folds it, Escape and letting go beside the
    /// sidebar change nothing, and Needs you neither moves nor lets anything above it.
    @Test func sectionHeadersDragWithTheMouse() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.dragSections() }
        }
    }

    private static func dragSections() async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: [
            Fixture.agent("asking", in: space, status: .blocked), Fixture.agent("done", in: space, order: 1, status: .done),
            Fixture.agent("idle", in: space, order: 2),
        ]))
        vm.settings.projectsEnabled = true
        let window = OffscreenWindow(size: CGSize(width: 232, height: 650), dark: true, SidebarView(vm: vm).shDensity(.standard))
        defer { window.close() }
        /// The middle of a header's title, in window coordinates.
        func header(_ section: SidebarActivitySection) -> CGPoint? {
            window.layout()
            guard let frame = window.controls().first(where: { $0.role == ControlRole.button && $0.label?.hasPrefix("\(section.title), ") == true })?.frame,
                  !frame.isEmpty else { return nil }
            let rect = window.window.convertFromScreen(frame)
            return CGPoint(x: rect.minX + 30, y: rect.midY)
        }
        func laidOut(_ sections: [SidebarActivitySection]) async throws {
            try await eventuallyOnMain("the headers to be laid out as \(sections.map(\.title))") {
                let tops = sections.compactMap { header($0)?.y }
                return tops.count == sections.count && tops == tops.sorted(by: >)
            }
        }
        let pointer = PointerDrag(window: window.window, throughApp: true)
        func move(from: CGPoint, to: CGPoint) async throws {
            try pointer.press(at: from)
            for step in 1...6 {
                try pointer.move(to: CGPoint(x: from.x + (to.x - from.x) * CGFloat(step) / 6, y: from.y + (to.y - from.y) * CGFloat(step) / 6))
                window.layout()
                await Task.yield()
            }
        }
        func escape() -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.window.windowNumber, context: nil,
                             characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        }
        let drag = vm.sidebarSectionDrag
        try await laidOut([.needsYou, .projects, .done, .recents])

        // Recents onto Needs you lands right under it.
        let top = try #require(header(.needsYou))
        try await move(from: try #require(header(.recents)), to: top)
        #expect(drag.section == .recents && drag.drop?.landing == .before(.projects))
        try pointer.release(at: top)
        try await laidOut([.needsYou, .recents, .projects, .done])
        #expect(vm.collapsedActivitySections.isEmpty, "a drag is not a click")
        let custom = vm.sidebarSectionOrder

        // Escape, with the button still down.
        try await move(from: try #require(header(.done)), to: top)
        #expect(drag.section == .done)
        let focused = vm.listFocused
        #expect(vm.handleNavigationKeyDown(escape()))
        #expect(drag.section == nil && vm.listFocused == focused, "Escape ends the drag and does nothing else")
        try pointer.move(to: top)
        try pointer.release(at: top)
        // Beside the sidebar.
        let away = CGPoint(x: 400, y: top.y)
        try await move(from: try #require(header(.done)), to: away)
        #expect(drag.section == .done && drag.drop == nil)
        try pointer.release(at: away)
        // Needs you itself.
        let bottom = try #require(header(.done))
        try await move(from: top, to: bottom)
        #expect(drag.section == nil)
        try pointer.release(at: bottom)
        #expect(vm.sidebarSectionOrder == custom && drag.section == nil)
        try await laidOut([.needsYou, .recents, .projects, .done])

        // The headers may still be sliding to their places: a click where one was a moment ago misses it.
        var last: CGPoint?, still = 0
        try await eventuallyOnMain("the headers to stop") {
            let now = header(.done)
            still = now != nil && now == last ? still + 1 : 0
            last = now
            return still >= 10
        }
        let done = try #require(last)
        try pointer.press(at: done)
        try pointer.release(at: done)
        try await eventuallyOnMain("a click folds Done, not \(vm.collapsedActivitySections), at \(done)") { vm.collapsedActivitySections == [.done] }
    }

    /// The list is lazy: resting at its edge brings the next header in, and the dragged one may go out of the list. It still lands.
    @Test func aDragOutlivesItsHeaderScrollingAway() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors { try await Self.dragPastTheEdge() }
        }
    }

    private static func dragPastTheEdge() async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        let done = (0..<30).map { Fixture.agent("done \($0)", in: space, order: $0, status: .done) }
        let vm = try await app.start(with: Fixture.state(spaces: [space], agents: done + [Fixture.agent("idle", in: space, order: 30)]))
        vm.settings.projectsEnabled = true
        let window = OffscreenWindow(size: CGSize(width: 232, height: 450), dark: true, SidebarView(vm: vm).shDensity(.standard))
        defer { window.close() }
        func header(_ section: SidebarActivitySection) -> CGPoint? {
            window.layout()
            guard let frame = window.controls().first(where: { $0.role == ControlRole.button && $0.label?.hasPrefix("\(section.title), ") == true })?.frame,
                  !frame.isEmpty else { return nil }
            let rect = window.window.convertFromScreen(frame)
            return CGPoint(x: rect.minX + 30, y: rect.midY)
        }
        try await eventuallyOnMain("Projects to be laid out") { header(.projects) != nil }
        #expect(vm.sidebarActivityItems.shownSections == [.projects, .done, .recents])
        let drag = vm.sidebarSectionDrag, pointer = PointerDrag(window: window.window, throughApp: true)
        let from = try #require(header(.projects))
        try pointer.press(at: from)
        // Down to the list's edge, over the footer, and rest there.
        for y in stride(from: from.y, through: 50, by: -10) {
            try pointer.move(to: CGPoint(x: from.x, y: y))
            window.layout()
            await Task.yield()
        }
        #expect(drag.section == .projects)
        try await eventuallyOnMain("the list to bring Recents in") { header(.recents) != nil && header(.projects) == nil }
        #expect(drag.section == .projects, "its header left the list, the drag didn't end")
        try pointer.move(to: CGPoint(x: from.x, y: 48))
        let landing = drag.drop?.landing
        #expect(landing == .before(.recents) || landing == .after(.recents), "at \(drag.pointer), \(String(describing: drag.drop))")
        try pointer.release(at: CGPoint(x: from.x, y: 48))
        #expect(drag.section == nil, "letting go ends it")
        try await eventuallyOnMain("Projects to land lower") { vm.sidebarActivityItems.shownSections.first == .done }
    }

    @Test func disclosuresAndMarkAllSeenTakeRealAccessibilityPresses() async {
        await #expect(processExitsWith: .success) {
            await recordingErrors {
                for density in SHDensity.allCases { try await Self.pressControls(density: density) }
            }
        }
    }

    private static func pressControls(density: SHDensity) async throws {
        AccessibilityNode.enable()
        let app = try AppHarness()
        defer { app.stop() }
        let space = Fixture.space("workspace", path: app.dir.path)
        var fixtures = [Fixture.agent("pinned", in: space), Fixture.agent("asking", in: space, order: 1, status: .blocked),
                        Fixture.agent("working", in: space, order: 2),
                        Fixture.agent("finished", in: space, order: 3, status: .done), Fixture.agent("idle", in: space, order: 4),
                        Fixture.agent("nightly", in: space, order: 5), Fixture.agent("lead", in: space, order: 6)]
        fixtures[6].agent.orchestrator = OrchestratorLead()
        var state = Fixture.state(spaces: [space], agents: fixtures)
        state.automations = [Automation(name: "nightly", prompt: "p", cwd: app.dir.path, agentID: fixtures[5].agent.id)]
        state.designs = [Design(name: "Dashboard", createdAt: 1, lastActiveAt: 2, boardCount: 4)]
        // The design is drawn: with the tool off this Mac would not show it, and the harness waits for the whole workspace.
        app.settings.designToolEnabled = true
        let vm = try await app.start(with: state)
        vm.pinThread(.local(fixtures[0].agent.id))
        var completed = vm.state
        completed.agents[2].status = .done
        vm.adopt(completed)
        // The child is the thread's own extension's to publish: the app asks its host for them every few seconds and drops any it was
        // handed another way, which a slow machine lets happen before the last press.
        app.publishChildren(fixtures[2].agent.id, [ChildRun(runID: "child", label: "worker", state: "running")])
        try await eventuallyOnMain("the app to read the host's child") { !vm.children(of: fixtures[2].agent.id).isEmpty }
        #expect(vm.sidebarActivityItems.contains(.header(.done, count: 1, collapsed: false)))
        let window = OffscreenWindow(size: CGSize(width: 232, height: 650), dark: true, SidebarView(vm: vm).shDensity(density))
        defer { window.close() }
        vm.settings.projectsEnabled = true
        // Needs you leads, then the standard order, drawn that way in the real window.
        func header(_ label: String) -> Control? {
            let matches = window.controls().filter { $0.role == ControlRole.button && $0.label == label }
            guard matches.count == 1, matches[0].isEnabled, !matches[0].frame.isEmpty else { return nil }
            return matches[0]
        }
        // Accessibility frames are in screen coordinates, where y grows upward: the higher row has the larger y.
        let labels = ["Needs you, 1, expanded", "Designs, 1, expanded", "Projects, 0, expanded", "Working, 1, expanded", "Done, 1, expanded", "Pinned, 1, expanded"]
        try await eventuallyOnMain("the expanded headers are laid out in order") {
            let tops = labels.compactMap { header($0)?.frame.maxY }
            return tops.count == labels.count && tops == tops.sorted(by: >)
        }
        // Its header is a real control: it folds and opens the group, and the folded group keeps its place.
        let projects = try #require(header("Projects, 0, expanded"))
        #expect(projects.frame.height >= HitArea.desktop.minimum)
        try window.press(try #require(projects.label))
        #expect(vm.collapsedActivitySections.contains(.projects))
        try await eventuallyOnMain("the folded Projects header is laid out above Working") {
            guard let projects = header("Projects, 0, collapsed"), let working = header("Working, 1, expanded") else { return false }
            return projects.frame.maxY > working.frame.maxY
        }
        try window.press("Projects, 0, collapsed")
        #expect(!vm.collapsedActivitySections.contains(.projects))
        // Every other group has one row in this fixture, but Groups, which sits behind Settings ▸ Experiments ▸ Thread groups.
        for section in SidebarActivitySection.allCases where section != .projects && section != .groups {
            try await eventuallyOnMain("\(section.title) disclosure") { window.layout(); return window.controls().contains { $0.label == "\(section.title), 1, expanded" } }
            let control = try window.press("\(section.title), 1, expanded")
            #expect(control.frame.height >= HitArea.desktop.minimum)
            #expect(vm.collapsedActivitySections.contains(section))
            let label = "\(section.title), 1, collapsed\(section == .working ? ", running" : "")"
            try await eventuallyOnMain("collapsed header") { window.layout(); return window.controls().contains { $0.label == label } }
            try window.press(label)
            #expect(!vm.collapsedActivitySections.contains(section))
        }
        let startingRow = try window.press("working, running")
        #expect(startingRow.frame.height >= HitArea.desktop.minimum)
        #expect(vm.selectedAgentID == fixtures[2].agent.id)
        #expect(vm.sidebarLists.working.map(\.id) == [.local(fixtures[2].agent.id)])
        #expect(vm.state.agents[2].status == .done, "the working row reflects children, not a rewritten parent turn")
        try window.press("finished, done")
        #expect(vm.selectedAgentID == fixtures[3].agent.id)
        #expect(vm.sidebarLists.done.count == 1, "opening Done does not mark it seen")
        let expandedButton = try window.press("Mark all seen")
        #expect(expandedButton.frame.height >= HitArea.desktop.minimum)
        #expect(vm.sidebarLists.done.isEmpty)
        #expect(vm.selectedAgentID == fixtures[3].agent.id, "Mark all seen does not change selection")
        #expect(!vm.collapsedActivitySections.contains(.done))
        #expect(vm.sidebarActivityItems.contains(.header(.pinned, count: 1, collapsed: false)))
        var next = vm.state
        let index = try #require(next.agents.firstIndex { $0.id == fixtures[3].agent.id })
        next.agents[index].status = .working
        vm.adopt(next)
        next.agents[index].status = .done
        vm.adopt(next)
        #expect(vm.sidebarLists.done.count == 1, "a new completion returns to Done")
        #expect(vm.sidebarActivityItems.contains(.header(.done, count: 1, collapsed: false)))
        vm.toggleActivitySection(.done)
        try await eventuallyOnMain("folded Done still has Mark all seen") { window.layout(); return window.controls().contains { $0.label == "Mark all seen" } }
        let button = try window.press("Mark all seen")
        #expect(button.frame.height >= HitArea.desktop.minimum)
        #expect(vm.sidebarLists.done.isEmpty)
        #expect(vm.selectedAgentID == fixtures[3].agent.id)
        #expect(vm.collapsedActivitySections.contains(.done), "the separate button does not toggle Done")
        try await eventuallyOnMain("Done header disappears") { window.layout(); return !window.controls().contains { $0.label?.hasPrefix("Done,") == true } }
        try window.press("idle, idle")
        #expect(vm.selectedAgentID == fixtures[4].agent.id)
        app.publishChildren(fixtures[2].agent.id, [ChildRun(runID: "child", label: "worker", state: "complete")])
        vm.toggleActivitySection(.done)
        try await eventuallyOnMain("the parent row to enter Done after its child finishes") { window.layout(); return window.controls().contains { $0.label == "working, done" } }
        try window.press("working, done")
        #expect(vm.selectedAgentID == fixtures[2].agent.id)
        try window.press("idle, idle")
        #expect(vm.sidebarLists.done.isEmpty && vm.sidebarLists.recents.contains { $0.id == .local(fixtures[2].agent.id) })
    }
}
