import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A Goal loop's steps across the Fleet (`fleet.dispatch.loop.v1`), between two real scratch hosts that share an origin. The loop lives
/// on MacBook Pro; Auto places its Suggest and Solutions steps on Mac mini, which has the room. Mac mini starts each as that loop's step
/// thread, checks what the thread reports, and sends it back; the cycle and its options are MacBook Pro's. A Mac on a Shepherd without
/// the capability is skipped by Auto and refused, with why, when it is named. Step threads run the stub pi; what their pi would report
/// is sent on Mac mini's extension socket.
@Suite("Loop steps across the Fleet", .mainActorExclusive)
@MainActor
struct LoopFleetTests {
    typealias D = FleetDispatchTests

    /// A goal loop over A's checkout, placed as `placement`.
    private func loop(on a: D.Mac, placement: LoopPlacement, name: String = "Checkout latency") async throws -> Automation {
        let automation = Automation(name: name, prompt: "Make checkout fast.", cwd: a.folder.path,
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9")),
                                    loop: LoopSpec(goal: "p95 of checkout under 300 ms", placement: placement))
        try await a.server.addAutomation(automation)
        return automation
    }

    /// A serves its automations (once per server).
    private func serve(_ a: D.Mac) {
        let hosting = a.server.headlessAutomationHosting(launch: { AgentLaunchSettings() }, defaults: { .stub })
        a.server.serveAutomations(hosting)
    }

    private func cycle(_ automation: Automation, on mac: D.Mac) async throws -> LoopCycle? {
        let server = mac.server
        return try await server.enqueue { @Sendable in try server.loopStore.cycles(automation.id).last }
    }

    private func launch(of id: AgentID) -> StubPi.Launch? {
        StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }
    }

    @Test func autoRunsSuggestAndSolutionsOnThePeerAndTheirReportsMoveTheOwnersCycle() async throws {
        let (a, b, _) = try await D.pair(busyA: 90, busyB: 10)
        defer { a.stop(); b.stop() }
        let automation = try await loop(on: a, placement: .auto)
        serve(a)

        try await a.server.startAutomation(automation.id)
        let suggest = try await b.runningThread()
        let first = try #require(try await cycle(automation, on: a))
        #expect(suggest.automationOrigin?.loopStep == LoopStepRef(cycleID: first.id, step: .suggest))
        #expect(suggest.automationOrigin?.automationID == automation.id && suggest.dispatchedFrom?.agentTitle == "Checkout latency")
        try await eventuallyOnMain("its pi to launch as the loop's step") { launch(of: suggest.id) != nil }
        #expect(launch(of: suggest.id)?.env["SHEPHERD_LOOP_STEP"] == "\(automation.id.rawValue):\(first.id.uuidString):suggest")
        #expect(launch(of: suggest.id)?.env["SHEPHERD_AUTOMATION"] == "1")
        #expect(!a.server.state.agents.contains { $0.automationOrigin?.loopStep != nil }, "nothing of the step runs on the loop's Mac")
        try await eventually("the cycle to say where Suggest runs") { @Sendable in
            try await cycle(automation, on: a)?.steps.first?.host == "Mac mini"
        }

        // Its report is checked on Mac mini, as the loop's Mac would check it, and goes back when its turn ends.
        guard case .error(_, let code, _) = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [
            LoopSuggestion(id: "1", title: "a"), LoopSuggestion(id: "2", title: "b"), LoopSuggestion(id: "3", title: "c"), LoopSuggestion(id: "4", title: "d"),
        ]), socket: b.host.socketPath) else { Issue.record("four suggestions were taken"); return }
        #expect(code == "invalid_report")
        let suggestions = [LoopSuggestion(id: "x", title: "Cache tax rates per region", impact: "p95 −80 ms"),
                           LoopSuggestion(id: "y", title: "Batch inventory lookups")]
        guard case .loopResult = try await ask(.loopSuggest(id: 2, agentID: suggest.id, suggestions: suggestions), socket: b.host.socketPath) else {
            Issue.record("the Suggest thread's report was refused"); return
        }
        guard case .loopResult = try await ask(.loopNote(id: 3, agentID: suggest.id, text: "Tax lookups dominate the trace."), socket: b.host.socketPath) else {
            Issue.record("the note was refused"); return
        }
        #expect(try await cycle(automation, on: a)?.phase == .suggesting, "nothing moves before the thread's turn ends")
        try b.report(suggest.id, .working)
        try b.report(suggest.id, .done)
        try await eventually("the report to move the owner's cycle") { @Sendable in try await cycle(automation, on: a)?.phase == .solving }
        let solving = try #require(try await cycle(automation, on: a))
        #expect(solving.suggestions.map(\.title) == ["Cache tax rates per region", "Batch inventory lookups"])
        #expect(solving.steps.first?.state == .done)
        let server = a.server
        let notes = await server.enqueueValue { @Sendable in server.loopStore.journal(automation.id, limit: 20).entries.filter { $0.kind == .note } }
        #expect(notes.map(\.text) == ["Tax lookups dominate the trace."] && notes.first?.detail == "from Suggest on Mac mini")

        // Solutions for the top suggestion goes to Mac mini too, and its options wait on the owner for a pick.
        var solutionsThread: Agent?
        try await D.wait("Solutions to run on Mac mini", timeout: .seconds(60)) {
            solutionsThread = b.dispatched.first { $0.automationOrigin?.loopStep?.step == .solutions }
            guard let id = solutionsThread?.dispatchedFrom?.dispatchID else { return false }
            return b.taken().first { $0.id == id }?.state == .running
        }
        let solutions = try #require(solutionsThread)
        #expect(solutions.automationOrigin?.loopStep?.suggestionID == "s1")
        let options = [LoopOption(id: "a", suggestionID: "", letter: "", title: "In-memory cache per region", recommended: true),
                       LoopOption(id: "b", suggestionID: "", letter: "", title: "Precompute at deploy")]
        guard case .loopResult = try await ask(.loopOptions(id: 4, agentID: solutions.id, options: options), socket: b.host.socketPath) else {
            Issue.record("the Solutions thread's options were refused"); return
        }
        try b.report(solutions.id, .working)
        try b.report(solutions.id, .done)
        try await eventually("the options to wait for a pick on the owner") { @Sendable in try await cycle(automation, on: a)?.phase == .picking }
        let picking = try #require(try await cycle(automation, on: a))
        #expect(picking.options.map(\.title) == ["In-memory cache per region", "Precompute at deploy"])
        #expect(picking.options.map(\.id) == ["s1-a", "s1-b"] && picking.options.first?.recommended == true)
        #expect(picking.steps.filter { $0.step == .solutions }.map(\.host) == ["Mac mini"])

        // The same step's create again (a retried send) starts no second thread.
        let record = try #require(a.sent().first { $0.loopStep?.step == .solutions })
        let aID = try await a.hostID()
        let create = FleetDispatchCreate(dispatchID: record.id, kind: .loopStep, task: record.task, title: record.title, repoKey: record.repoKey,
                                         commitSHA: record.commitSHA, from: FleetDispatchSender(hostID: aID, hostName: "MacBook Pro", agentTitle: record.parentTitle),
                                         loopStep: record.loopStep)
        let again = try await b.connectAsPeer(a).fleetDispatchCreate(create)
        #expect(again.id == record.id && again.remoteAgentID == solutions.id)
        #expect(b.dispatched.filter { $0.automationOrigin?.loopStep?.step == .solutions }.count == 1)
    }

    /// After a reconnect the answer to the loop's Mac's status question can arrive before the step's own push: the report comes with it.
    @Test func aFinishedStepLearnedFromAStatusAnswerStillBringsItsReport() async throws {
        let (a, b, _) = try await D.pair(busyA: 90, busyB: 10)
        defer { a.stop(); b.stop() }
        let automation = try await loop(on: a, placement: .auto)
        serve(a)
        try await a.server.startAutomation(automation.id)
        let suggest = try await b.runningThread()
        // Mac mini can't push: only the answer to a question reaches MacBook Pro.
        let link = b.server.queue.sync { () -> ((UUID) -> RemoteHostClient?)? in
            let client = b.server.fleet?.dispatch.client
            b.server.fleet?.dispatch.client = { @Sendable _ in nil }
            return client
        }
        guard case .loopResult = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [
            LoopSuggestion(id: "x", title: "Cache tax rates per region"), LoopSuggestion(id: "y", title: "Batch inventory lookups"),
        ]), socket: b.host.socketPath) else { Issue.record("the Suggest thread's report was refused"); return }
        try b.report(suggest.id, .working)
        try b.report(suggest.id, .done)
        try await D.wait("Mac mini to hold the result") { b.taken().first?.state == .delivering }
        a.server.queue.sync { a.server.fleet?.dispatch.reconcile() }
        try await eventually("the report to move the owner's cycle") { @Sendable in try await cycle(automation, on: a)?.phase == .solving }
        #expect(try await cycle(automation, on: a)?.suggestions.map(\.title) == ["Cache tax rates per region", "Batch inventory lookups"])
        // The push that follows changes nothing.
        b.server.queue.sync {
            if let link { b.server.fleet?.dispatch.client = link }
            b.server.fleet?.dispatch.pushPending()
        }
        try await D.wait("the late push to be taken") { b.taken().first { $0.loopStep?.step == .suggest }?.state == .done }
        #expect(try await cycle(automation, on: a)?.steps.first?.state == .done)
    }

    /// A step on another Mac that ends its turn to wait on background helpers sends no result yet: its thread can still report,
    /// and the report goes back once they end.
    @Test func aStepOnThePeerWaitingOnHelpersIsReportedOnlyAfterThem() async throws {
        let (a, b, _) = try await D.pair(busyA: 90, busyB: 10)
        defer { a.stop(); b.stop() }
        b.server.setHelperGraceForTests(.milliseconds(200))
        let automation = try await loop(on: a, placement: .auto)
        serve(a)

        try await a.server.startAutomation(automation.id)
        let suggest = try await b.runningThread()
        let server = b.server
        try await eventuallyOnMain("its pi to launch") { launch(of: suggest.id) != nil }
        let helpers = try ExtensionClient(path: b.host.socketPath)
        defer { helpers.closeConnection() }
        try helpers.send(.setAgentChildren(agentID: suggest.id, children: [ChildRun(runID: "helper", label: "Helper", state: "running")]))
        try await eventually("the helper") { @Sendable in server.isWaitingOnHelpers(suggest.id) }
        try helpers.send(.setAgentStatus(agentID: suggest.id, status: .working))
        try helpers.send(.setAgentStatus(agentID: suggest.id, status: .done))
        try await eventuallyOnMain("its turn to end") { server.state.agents.first { $0.id == suggest.id }?.status == .done }

        guard case .loopResult = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [LoopSuggestion(id: "x", title: "Cache tax rates")]),
                                               socket: b.host.socketPath) else {
            Issue.record("the step was over while its helper ran"); return
        }
        #expect(try await cycle(automation, on: a)?.phase == .suggesting)

        try helpers.send(.setAgentChildren(agentID: suggest.id, children: [ChildRun(runID: "helper", label: "Helper", state: "complete")]))
        try await eventually("the report to move the owner's cycle") { @Sendable in try await cycle(automation, on: a)?.phase == .solving }
        #expect(try await cycle(automation, on: a)?.suggestions.map(\.title) == ["Cache tax rates"])
    }

    /// A step on another Mac that has reported is over when its turn ends, even while a helper is unfinished. A note alone isn't its report.
    @Test func aStepOnThePeerThatReportedGoesBackWhileAHelperRuns() async throws {
        let (a, b, _) = try await D.pair(busyA: 90, busyB: 10)
        defer { a.stop(); b.stop() }
        let automation = try await loop(on: a, placement: .auto)
        serve(a)

        try await a.server.startAutomation(automation.id)
        let suggest = try await b.runningThread()
        let server = b.server
        func status() -> AgentStatus? { server.state.agents.first { $0.id == suggest.id }?.status }
        try await eventuallyOnMain("its pi to launch") { launch(of: suggest.id) != nil }
        let helpers = try ExtensionClient(path: b.host.socketPath)
        defer { helpers.closeConnection() }
        try helpers.send(.setAgentChildren(agentID: suggest.id, children: [ChildRun(runID: "helper", label: "Helper", state: "running")]))
        try await eventually("the helper") { @Sendable in server.isWaitingOnHelpers(suggest.id) }

        guard case .loopResult = try await ask(.loopNote(id: 1, agentID: suggest.id, text: "Tax lookups dominate the trace."), socket: b.host.socketPath) else {
            Issue.record("the note was refused"); return
        }
        try helpers.send(.setAgentStatus(agentID: suggest.id, status: .working))
        try helpers.send(.setAgentStatus(agentID: suggest.id, status: .done))
        try await eventuallyOnMain("its turn to end") { status() == .done }
        guard case .loopResult = try await ask(.loopSuggest(id: 2, agentID: suggest.id, suggestions: [LoopSuggestion(id: "x", title: "Cache tax rates")]),
                                               socket: b.host.socketPath) else {
            Issue.record("a note alone ended the step"); return
        }

        try helpers.send(.setAgentStatus(agentID: suggest.id, status: .working))
        try helpers.send(.setAgentStatus(agentID: suggest.id, status: .done))
        try await eventually("the report to move the owner's cycle") { @Sendable in try await cycle(automation, on: a)?.phase == .solving }
        #expect(try await cycle(automation, on: a)?.suggestions.map(\.title) == ["Cache tax rates"])
        #expect(server.isWaitingOnHelpers(suggest.id), "its helper still runs")
    }

    /// A Mac on an older Shepherd (no `fleet.dispatch.loop.v1`): Auto keeps the step on a Mac that runs one, here, though the older
    /// Mac has more room; a loop that names it fails the step with why, and nothing is sent to it.
    @Test func aMacWithoutLoopStepsIsSkippedByAutoAndRefusedWhenNamed() async throws {
        let (a, b, _) = try await D.pair(busyA: 90, busyB: 10)
        defer { a.stop(); b.stop() }
        let bID = try await b.hostID()
        a.server.queue.sync {
            a.server.fleet?.dispatch.capabilityOverride = {
                $0 == bID ? Set(RemoteProtocol.fleetLinkClientCapabilities).subtracting([RemoteProtocol.fleetDispatchLoopCapability]) : nil
            }
        }
        let auto = try await loop(on: a, placement: .auto)
        let named = try await loop(on: a, placement: .mac(hostID: bID), name: "Bug backlog")
        serve(a)
        try await a.server.startAutomation(auto.id)
        try await eventuallyOnMain("Suggest to start here") {
            a.server.state.agents.contains { $0.automationOrigin?.automationID == auto.id && $0.automationOrigin?.loopStep?.step == .suggest }
        }
        #expect(b.dispatched.isEmpty && a.sent().isEmpty, "the older Mac is never sent the step")

        try await a.server.startAutomation(named.id)
        try await eventually("the step to fail with why") { @Sendable in try await cycle(named, on: a)?.steps.first?.state == .failed }
        let failed = try #require(try await cycle(named, on: a)?.steps.first)
        #expect(failed.failure?.contains("a Shepherd that runs loop steps") == true, "\(failed.failure ?? "")")
        #expect(b.dispatched.isEmpty && b.taken().isEmpty)
    }

    /// A Pause after the schedule claim snapshots its epoch must fence the cycle before it can
    /// place Suggest on another Mac. Resume drops that claim instead of replaying the Fleet step.
    @Test func loopUpdatePauseAfterClaimEpochDoesNotDispatchOrReplayFleetStep() async throws {
        let (a, b, _) = try await D.pair(busyA: 90, busyB: 10)
        defer { a.stop(); b.stop() }
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let automation = Automation(name: "Checkout latency", prompt: "Make checkout fast.", cwd: a.folder.path,
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
                                    loop: LoopSpec(goal: "p95 of checkout under 300 ms", placement: .auto))
        try await a.server.addAutomation(automation)
        serve(a)
        await a.server.automationTriggers.setTestClock({ t0 })
        await a.server.automationTriggers.tick()
        await a.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3_700) })

        var reaches = 0
        var releases: [CheckedContinuation<Void, Never>] = []
        a.server.cycleBeginGate = {
            reaches += 1
            await withCheckedContinuation { continuation in releases.append(continuation) }
        }
        defer {
            a.server.cycleBeginGate = nil
            releases.forEach { $0.resume() }
        }
        let tick = Task { await a.server.automationTriggers.tick() }
        try await D.wait("the claimed start to snapshot its epoch") { !releases.isEmpty }

        guard case .loopResult = try await ask(.updateLoop(id: 1, agentID: AgentID(rawValue: "planner"), automationID: automation.id,
                                                           name: nil, prompt: nil, cwd: nil, enabled: nil, settings: nil, paused: true),
                                               socket: a.host.socketPath) else {
            Issue.record("loop_update Pause was refused")
            return
        }
        #expect(await a.server.automationTriggers.status(of: automation).state == .paused)

        releases.forEach { $0.resume() }
        releases.removeAll()
        await tick.value
        #expect(reaches == 1, "one claimed start reached the post-epoch gate")
        #expect(try await cycle(automation, on: a) == nil, "Pause refuses cycle creation")
        #expect(a.server.state.agents.allSatisfy { $0.automationOrigin?.automationID != automation.id })
        #expect(a.sent().isEmpty && b.dispatched.isEmpty && b.taken().isEmpty,
                "Pause prevents the loop step from reaching the peer")

        guard case .loopResult = try await ask(.updateLoop(id: 2, agentID: AgentID(rawValue: "planner"), automationID: automation.id,
                                                           name: nil, prompt: nil, cwd: nil, enabled: nil, settings: nil, paused: false),
                                               socket: a.host.socketPath) else {
            Issue.record("loop_update Resume was refused")
            return
        }
        await a.server.automationTriggers.tick()
        #expect(try await cycle(automation, on: a) == nil, "Resume does not replay the claimed schedule")
        #expect(a.server.state.agents.allSatisfy { $0.automationOrigin?.automationID != automation.id })
        #expect(a.sent().isEmpty && b.dispatched.isEmpty && b.taken().isEmpty,
                "the refused Fleet step never reappears after Resume")
    }

    /// A reviewed pending event carries its trigger claim through the server callback and Fleet
    /// placement. Pause/Resume invalidates the old claim; a fresh reviewed event still dispatches.
    @Test func reviewedPendingClaimEpochFencesPauseAndPreservesFleetPlacement() async throws {
        let (a, b, _) = try await D.pair(busyA: 90, busyB: 10)
        defer { a.stop(); b.stop() }
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let automation = Automation(name: "Checkout latency", prompt: "Make checkout fast.", cwd: a.folder.path,
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
                                    limits: AutomationLimits(maxConcurrent: 0, maxPerDay: 1),
                                    loop: LoopSpec(goal: "p95 of checkout under 300 ms", placement: .auto))
        try await a.server.addAutomation(automation)
        serve(a)
        await a.server.automationTriggers.setTestClock({ t0 })
        await a.server.automationTriggers.tick()
        await a.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3_700) })
        await a.server.automationTriggers.tick()

        let suggest = try await b.runningThread()
        guard case .loopResult = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [
            LoopSuggestion(id: "x", title: "Cache tax rates per region"),
            LoopSuggestion(id: "y", title: "Batch inventory lookups"),
        ]), socket: b.host.socketPath) else { Issue.record("the Suggest report was refused"); return }
        try b.report(suggest.id, .working)
        try b.report(suggest.id, .done)
        var solutionsThread: Agent?
        try await D.wait("Solutions to run on the peer", timeout: .seconds(60)) {
            solutionsThread = b.dispatched.first { $0.automationOrigin?.automationID == automation.id && $0.automationOrigin?.loopStep?.step == .solutions }
            guard let dispatchID = solutionsThread?.dispatchedFrom?.dispatchID else { return false }
            return b.taken().first { $0.id == dispatchID }?.state == .running
        }
        let solutions = try #require(solutionsThread)
        let optionsResult = try await ask(.loopOptions(id: 2, agentID: solutions.id, options: [
            LoopOption(id: "a", suggestionID: "", letter: "", title: "In-memory cache per region", recommended: true),
            LoopOption(id: "b", suggestionID: "", letter: "", title: "Precompute at deploy"),
        ]), socket: b.host.socketPath)
        guard case .loopResult = optionsResult else {
            if case .error(_, let code, let message) = optionsResult { Issue.record("Solutions report refused (\(code)): \(message)") }
            else { Issue.record("the Solutions report was refused") }
            return
        }
        try b.report(solutions.id, .working)
        try b.report(solutions.id, .done)
        try await D.wait("the first cycle to reach Pick") { try await cycle(automation, on: a)?.phase == .picking }
        let picking = try #require(try await cycle(automation, on: a))
        try await a.server.enqueue { @Sendable in
            try a.server.loopControl(automation.id, cycleID: picking.id, revision: picking.revision,
                                     .pick(optionID: try #require(picking.options.first?.id), text: nil, by: .person))
        }
        try await D.wait("the first cycle to move beyond Pick") { try await cycle(automation, on: a)?.phase == .building }

        // The daily cap leaves this next scheduled event pending for an explicitly reviewed Run.
        await a.server.automationTriggers.setTestClock({ t0.addingTimeInterval(7_300) })
        await a.server.automationTriggers.tick()
        let pending = try #require((await a.server.automationTriggers.status(of: automation)).pending.first)
        let currentAutomation = try #require(a.server.state.automations.first { $0.id == automation.id })
        let runs = await a.server.automationRuns(automation.id)
        let cycles = try await a.server.enqueue { @Sendable in try a.server.loopStore.cycles(automation.id) }
        let staleScope = try #require(AutomationDeliveryScope(request: .runEvent(eventID: pending.id),
                                                              automation: currentAutomation, runs: runs, cycles: cycles))
        let oldCycleCount = cycles.count
        let peerStepCount = b.dispatched.filter { $0.automationOrigin?.automationID == automation.id }.count
        var release: CheckedContinuation<Void, Never>?
        a.server.triggeredStartGate = { await withCheckedContinuation { release = $0 } }
        let staleStart = Task {
            try await a.server.automationTriggers.runPending(currentAutomation, eventID: pending.id, scope: staleScope)
        }
        try await D.wait("the reviewed claim to reach the launch gate") { release != nil }
        try await a.server.pauseAutomationTriggers(automation.id)
        try await a.server.automationTriggers.resume(automation.id)
        release?.resume()
        release = nil
        do {
            try await staleStart.value
            Issue.record("Pause/Resume must refuse a reviewed start from the old claim epoch")
        } catch let failure as AgentStartFailure {
            #expect(failure.message.contains("stopped"))
        }
        a.server.triggeredStartGate = nil
        #expect((await a.server.automationTriggers.status(of: currentAutomation)).state == .active)
        #expect((await a.server.automationTriggers.status(of: currentAutomation)).pending.allSatisfy { $0.id != pending.id })
        #expect(await a.server.automationRuns(automation.id) == runs, "the stale refusal does not record a new run")
        #expect(try await a.server.enqueue { @Sendable in try a.server.loopStore.cycles(automation.id).count } == oldCycleCount)
        #expect(b.dispatched.filter { $0.automationOrigin?.automationID == automation.id }.count == peerStepCount)

        // A fresh due event can still be reviewed and placed on the peer with the same scope checks.
        await a.server.automationTriggers.setTestClock({ t0.addingTimeInterval(10_900) })
        await a.server.automationTriggers.tick()
        let fresh = try #require((await a.server.automationTriggers.status(of: currentAutomation)).pending.first)
        let freshRuns = await a.server.automationRuns(automation.id)
        let freshCycles = try await a.server.enqueue { @Sendable in try a.server.loopStore.cycles(automation.id) }
        let freshScope = try #require(AutomationDeliveryScope(request: .runEvent(eventID: fresh.id),
                                                              automation: currentAutomation, runs: freshRuns, cycles: freshCycles))
        try await a.server.automationTriggers.runPending(currentAutomation, eventID: fresh.id, scope: freshScope)
        try await D.wait("the fresh reviewed cycle to reach Fleet") {
            b.dispatched.filter { $0.automationOrigin?.automationID == automation.id }.count > peerStepCount
        }
        #expect(try await a.server.enqueue { @Sendable in try a.server.loopStore.cycles(automation.id).count } == oldCycleCount + 1)
    }
}
