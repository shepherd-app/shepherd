import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport
import Testing
@testable import ShepherdApp
@testable import ShepherdSidebar

/// The Automations page's New automation, Edit, switch and Delete, on this Mac's server and on a
/// host over the remote protocol: each lands on the host that owns the automation, and the page
/// reads it back from that host's state.
@Suite("Automations page actions", .mainActorExclusive)
@MainActor
struct AutomationsPageActionTests {
    @Test func thisMacsAutomationIsCreatedEditedSwitchedAndDeletedFromThePage() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let vm = try await app.start()
        let draft = RemoteAutomationDraft(name: "Triage new issues", prompt: "triage", cwd: app.dir.path, enabled: false)

        try await vm.saveAutomation(nil, host: PageHost.localID, draft: draft)
        let saved = try #require(app.server.state.automations.first)
        #expect(saved.name == "Triage new issues" && !saved.enabled && saved.agentID == nil, "saving starts no run")
        let key = AutomationKey(host: PageHost.localID, automation: saved.id)
        #expect(vm.automationsPageSelection == key)
        #expect(vm.automationsPage.rows.map(\.host) == ["This Mac"])
        #expect(vm.automationsPage.detail?.name == "Triage new issues")

        var edited = draft
        edited.name = "Triage overnight issues"
        edited.prompt = "triage what came in overnight"
        try await vm.saveAutomation(key, host: PageHost.localID, draft: edited)
        #expect(app.server.state.automations.map(\.name) == ["Triage overnight issues"])
        #expect(app.server.state.automations.first?.id == saved.id)

        vm.setAutomationEnabled(key, true)
        try await eventuallyOnMain("the switch to land") { app.server.state.automations.first?.enabled == true }
        #expect(vm.automationsPage.rows.first?.enabled == true)

        await vm.loadAutomationPageRuns()
        #expect(vm.localAutomationRuns[saved.id] == [], "the run log read, with no runs yet")
        #expect(vm.automationsPage.detail?.runsNote == "No runs yet.")

        vm.deleteAutomation(key)
        try await eventuallyOnMain("the automation to go") { app.server.state.automations.isEmpty }
        #expect(vm.automationsPageSelection == nil)
        #expect(vm.automationsPage.emptyText?.hasPrefix("No loops yet") == true)
    }

    @Test func aHostsAutomationIsCreatedEditedSwitchedAndDeletedOnTheHost() async throws {
        let local = try AppHarness(), remote = try RemoteHostHarness()
        defer { local.stop(); remote.stop() }
        let vm = try await local.start()
        try await remote.host.start(with: ShepherdState())
        let connection = try await remote.connect(local.remoteHosts, name: "build-01")
        let host = remote.host.server
        #expect(vm.automationEditorHosts.map(\.name) == ["This Mac", "build-01"])

        let draft = RemoteAutomationDraft(name: "Nightly migrations dry run", prompt: "migrate", cwd: remote.host.dir.path,
                                          enabled: false)
        try await vm.saveAutomation(nil, host: connection.id, draft: draft)
        try await eventuallyOnMain("the host to save it") { !host.state.automations.isEmpty }
        let saved = try #require(host.state.automations.first)
        #expect(saved.name == draft.name && saved.agentID == nil)
        let key = AutomationKey(host: connection.id, automation: saved.id)
        #expect(vm.automationsPageSelection == key)
        try await eventuallyOnMain("the host's state to reach the page") {
            vm.automationsPage.rows.map(\.host) == ["build-01"]
        }

        var edited = draft
        edited.prompt = "migrate against a copy of prod"
        try await vm.saveAutomation(key, host: connection.id, draft: edited)
        try await eventuallyOnMain("the host to take the edit") {
            host.state.automations.map(\.prompt) == ["migrate against a copy of prod"]
        }

        vm.setAutomationEnabled(key, true)
        try await eventuallyOnMain("the host to switch it on") {
            host.state.automations.first?.enabled == true && !vm.remoteAutomationsPending.contains(key)
        }
        await vm.loadAutomationPageRuns()
        #expect(vm.remoteAutomationRuns[key] == [])

        vm.deleteAutomation(key)
        try await eventuallyOnMain("the host to delete it") {
            host.state.automations.isEmpty && !vm.remoteAutomationsPending.contains(key)
        }
    }

    @Test func uncertainSidebarAndDetailRequireTheSameCurrentDecision() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let automation = Automation(name: "Review", prompt: "Review", cwd: app.dir.path, enabled: false)
        let vm = try await app.start(with: ShepherdState(spaces: [Fixture.space(path: app.dir.path)], automations: [automation]))
        let key = AutomationKey(host: PageHost.localID, automation: automation.id)
        let failed = AutomationRun(startedAt: 1, endedAt: 2, result: .failed, agentID: AgentID(),
                                   startup: .init(phase: .failed, delivery: .uncertain))
        let later = AutomationRun(startedAt: 3, endedAt: 4, result: .finished)
        vm.localAutomationRuns[automation.id] = [failed, later]
        vm.runAutomationNow(automation.id)
        let review = try #require(vm.automationDeliveryReview)
        vm.automationDeliveryReview = nil
        #expect(vm.automationsPage.detail?.uncertainRun?.agent == nil)
        #expect(vm.automationsPage.detail?.uncertainRun?.failure?.contains("unavailable") == true)
        vm.runAutomation(key)
        #expect(vm.automationDeliveryReview == review)
        vm.localAutomationRuns[automation.id] = [later]
        vm.confirmDelivery(review)
        #expect(vm.remoteActionError == AutomationDeliveryReview.changed)
        #expect(app.server.state.agents.isEmpty)
    }

    @Test func unconfiguredRunNowDoesNotChooseAProvider() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        let automation = Automation(name: "No default", prompt: "watch", cwd: app.dir.path, enabled: false)
        let vm = try await app.start(with: ShepherdState(spaces: [Fixture.space(path: app.dir.path)], automations: [automation]))
        vm.runAutomation(AutomationKey(host: PageHost.localID, automation: automation.id))
        try await eventuallyOnMain("the missing model refusal") { vm.remoteActionError != nil }
        #expect(vm.remoteActionError?.contains(LaunchInventory.Problem.invalidModel.localizedDescription) == true)
        #expect(app.server.state.agents.isEmpty)
    }

    /// Run Now from the page starts a run on this Mac, its detail lists the run, and opening the
    /// run's thread leaves the page for that thread.
    @Test func runNowStartsARunWhoseThreadOpensFromThePage() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        // The synthetic catalog alone isn't a user selection.
        app.settings.defaultModel = "stub/model-a"
        let automation = Automation(name: "watch CI", prompt: "watch the build", cwd: app.dir.path, enabled: false)
        let vm = try await app.start(with: ShepherdState(spaces: [Fixture.space(path: app.dir.path)], automations: [automation]))
        let key = AutomationKey(host: PageHost.localID, automation: automation.id)
        vm.openDestination(.automations)
        vm.automationsPageSelection = key
        #expect(vm.shownDestination == .automations)

        vm.runAutomation(key)
        try await eventuallyOnMain("the run to start", timeout: .seconds(30)) {
            app.server.state.automations.first?.agentID != nil
        }
        let run = try #require(app.server.state.automations.first?.agentID)
        await vm.loadAutomationPageRuns()
        let thread = try #require(vm.automationsPage.detail?.runs.first?.thread)
        #expect(thread == FleetRef(host: PageHost.localID, agent: run))

        vm.openThread(thread)
        #expect(vm.selectedAgentID == run)
        #expect(vm.destination == nil && vm.shownDestination == nil, "a run's thread takes the column off the page")
    }

    // MARK: Loops

    private func goalLoop(_ app: AppHarness) -> Automation {
        Automation(name: "Checkout latency", prompt: "Measure before and after.", cwd: app.dir.path, enabled: false,
                   trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9;BYMINUTE=0")),
                   loop: LoopSpec(goal: "p95 under 300 ms", metric: LoopMetricSpec(source: .command("scripts/bench.sh"), unit: "ms", target: 300)))
    }

    private func picking(revision: UInt64, id: UUID = UUID()) -> LoopCycle {
        LoopCycle(id: id, number: 7, revision: revision, startedAt: Date().timeIntervalSince1970 - 900, phase: .picking,
                  suggestions: [LoopSuggestion(id: "tax", title: "Cache tax rates per region", state: .solved)],
                  options: [LoopOption(id: "a", suggestionID: "tax", letter: "A", title: "Precompute at deploy"),
                            LoopOption(id: "b", suggestionID: "tax", letter: "B", title: "In-memory cache", recommended: true)])
    }

    /// Loops are on with no switch: the page is Loops, Goals over Runs, the Goal loop's card in place of the detail and its
    /// cycle read from the host. An automation saved before Loops is a Run loop that reads and opens as it always did.
    @Test func theListIsLoopsAndAnAutomationFromBeforeIsARunLoop() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let loop = goalLoop(app)
        let run = Automation(name: "Nightly migrations dry run", prompt: "migrate", cwd: app.dir.path, enabled: false,
                             trigger: .schedule(AutomationSchedule(rrule: "FREQ=DAILY;BYHOUR=2;BYMINUTE=0")))
        let vm = try await app.start(with: ShepherdState(automations: [loop, run]))
        let key = AutomationKey(host: PageHost.localID, automation: loop.id)
        try app.server.queue.sync { try app.server.loopStore.saveCycle(loop.id, picking(revision: 3)) }
        vm.automationsPageSelection = key

        await vm.loadLoops()
        let model = vm.automationsPage
        #expect(vm.loopRecords[key]?.latest?.revision == 3, "the Goal loop's cycle is read with no setting")
        #expect(model.goalRows.map(\.name) == ["Checkout latency"] && model.runRows.map(\.name) == ["Nightly migrations dry run"])
        #expect(model.goalRows.first?.loop?.last?.hasPrefix("Pick waits on you") == true)
        #expect(model.runRows.first?.loop?.goal == "One thread per event")
        #expect(model.loopCard?.canPick == true, "a pick that waits can be answered")
        #expect(model.detail == nil, "the card stands in for the detail")

        // The automation from before: unchanged on the host, and its detail is the one it always had.
        vm.automationsPageSelection = AutomationKey(host: PageHost.localID, automation: run.id)
        let runs = vm.automationsPage
        #expect(app.server.state.automations.first { $0.id == run.id } == run)
        #expect(runs.loopCard == nil && runs.detail?.name == "Nightly migrations dry run" && runs.detail?.prompt == "migrate")
    }

    /// Pick sends the cycle's revision: a cycle that moved on since it was read is refused and read again
    /// (the host's push names the loop and cycle that changed), and a pick on what was read again passes the fence.
    @Test func pickCarriesTheCyclesRevision() async throws {
        // The pick starts a Build thread: on the stub pi, never a model.
        try StubPi.installAsEngine()
        let app = try AppHarness()
        defer { app.stop() }
        var loop = goalLoop(app)
        loop.enabled = true
        let vm = try await app.start(with: ShepherdState(automations: [loop]))
        let key = AutomationKey(host: PageHost.localID, automation: loop.id)
        let id = UUID()
        try app.server.queue.sync { try app.server.loopStore.saveCycle(loop.id, picking(revision: 3, id: id)) }
        try await eventuallyOnMain("the host's push to bring the cycle") { vm.loopRecords[key]?.latest?.revision == 3 }
        let read = try #require(vm.loopRecords[key]?.latest)
        #expect(vm.automationsPage.loopCard?.canPick == true)

        // The host moves on (another client picked, or the cycle changed) before this pick lands.
        try app.server.queue.sync { try app.server.loopStore.saveCycle(loop.id, picking(revision: 4, id: id)) }
        let stale = await #expect(throws: AgentStartFailure.self) {
            try await vm.pickLoopOption(key, cycle: read, optionID: "b", text: nil)
        }
        #expect(stale?.message.contains("moved on") == true)
        try await eventuallyOnMain("the loop to be read again") { vm.loopRecords[key]?.latest?.revision == 4 }

        let current = try #require(vm.loopRecords[key]?.latest)
        try await vm.pickLoopOption(key, cycle: current, optionID: "b", text: nil)
        try await eventuallyOnMain("the host to take the pick and the page to read it") {
            vm.loopRecords[key]?.latest?.pick?.optionID == "b" && vm.loopRecords[key]?.latest?.phase != .picking
        }
        #expect(vm.automationsPage.loopCard?.canPick == false, "nothing waits on a pick any more")
    }

    /// A loop's banner names its loop: clicking a Pick's opens the loop with its pick sheet, and any other
    /// loop banner opens the loop. Before, every automation banner opened Fleet.
    @Test func aPickBannerOpensThePickSheet() async throws {
        let app = try AppHarness()
        defer { app.stop() }
        let loop = goalLoop(app)
        let vm = try await app.start(with: ShepherdState(automations: [loop]))
        let key = AutomationKey(host: PageHost.localID, automation: loop.id)
        let target = BannerTarget.host(AgentBanners.automationsHost)
        vm.respond(to: BannerResponse(target: target, action: nil, text: nil, question: nil, loop: loop.id, loopKind: .pick))
        #expect(vm.loopPage == key && vm.loopPickRequest == key && vm.automationsPageSelection == key)
        vm.loopPickRequest = nil
        vm.loopPage = nil
        vm.respond(to: BannerResponse(target: target, action: .open, text: nil, question: nil, loop: loop.id, loopKind: .goalMet))
        #expect(vm.loopPage == key && vm.loopPickRequest == nil, "a loop's other news opens the loop, not the pick")
    }

    /// Another host's loop pushes its change (to a client that lists loops.v1): the Mac reads that loop at once, so its
    /// Pick shows in the sidebar's Needs you without waiting for the minute's poll.
    @Test func aHostsLoopChangeIsReadAtOnce() async throws {
        let local = try AppHarness(), remote = try RemoteHostHarness()
        defer { local.stop(); remote.stop() }
        let vm = try await local.start()
        var loop = goalLoop(remote.host)
        loop.enabled = true
        try await remote.host.start(with: ShepherdState(automations: [loop]))
        let connection = try await remote.connect(local.remoteHosts, name: "build-01")
        let key = AutomationKey(host: connection.id, automation: loop.id)
        try await eventuallyOnMain("the host to serve loops") { vm.loopHostKey(key) != nil }
        await vm.loadLoops(host: connection.id)
        #expect(vm.loopRecords[key]?.latest == nil, "no cycle yet")

        let server = remote.host.server
        try server.queue.sync { try server.loopStore.saveCycle(loop.id, picking(revision: 3)) }
        try await eventuallyOnMain("the host's push to bring the cycle") { vm.loopRecords[key]?.latest?.phase == .picking }
        #expect(vm.sidebarLists.automationRows.first { $0.key == key }?.waitsOnPick == true)
    }

    /// New loop from the Performance built-in, then Run now: the host saves the Goal loop, its first
    /// cycle's Suggest thread starts, and the page and the sidebar show the cycle on its step.
    @Test func aLoopMadeFromABuiltInRunsItsFirstCycle() async throws {
        try StubPi.installAsEngine()
        let app = try AppHarness()
        app.settings.defaultModel = "stub/model-a"
        defer { app.stop() }
        let vm = try await app.start(with: ShepherdState(spaces: [Fixture.space(path: app.dir.path)]))
        var form = LoopSpecForm()
        let performance = try #require(LoopTemplate.builtIns.first { $0.id == "performance" })
        form.apply(performance)
        form.metricText = "scripts/bench-checkout.sh --p95"
        form.target = "300"
        let spec = try #require(try form.spec())
        let draft = RemoteAutomationDraft(name: "Checkout latency", prompt: performance.prompt, cwd: app.dir.path, enabled: true,
                                          settings: AutomationSettings(trigger: performance.trigger), loop: spec)
        try await vm.saveAutomation(nil, host: PageHost.localID, draft: draft)
        let saved = try #require(app.server.state.automations.first)
        #expect(saved.loop?.metric?.target == 300 && saved.loop?.goal == spec.goal)
        let key = AutomationKey(host: PageHost.localID, automation: saved.id)
        try await eventuallyOnMain("the page to list it under Goals") { vm.automationsPage.goalRows.map(\.key) == [key] }

        vm.runAutomation(key)
        try await eventuallyOnMain("the first cycle to reach the page", timeout: .seconds(30)) {
            vm.loopRecords[key]?.latest?.number == 1
        }
        let cycle = try #require(vm.loopRecords[key]?.latest)
        #expect(cycle.steps.first?.step == .suggest)
        try await eventuallyOnMain("the Suggest step to start or fail") {
            guard let step = vm.loopRecords[key]?.latest?.steps.first else { return false }
            return step.state == .failed || step.agentID.map { id in vm.state.agents.contains { $0.id == id } } == true
        }
        let step = try #require(vm.loopRecords[key]?.latest?.steps.first)
        #expect(step.state != .failed, "Suggest startup failed: \(step.failure ?? step.startup?.phase.rawValue ?? "unknown")")
        guard step.state != .failed else { return }
        try await eventuallyOnMain("the Suggest thread to sit under its loop") {
            vm.sidebarLists.automations.contains { $0.foldedUnder == key && $0.title == "Suggest · Cycle 1" }
        }
    }
}
