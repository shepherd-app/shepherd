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
        let hosting = a.server.headlessAutomationHosting(launch: { AgentLaunchSettings() }, defaults: {
            AutomationHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                       worktreeFetchBeforeCreate: false, projectsEnabled: false)
        })
        a.server.serveAutomations(hosting)
    }

    private func cycle(_ automation: Automation, on mac: D.Mac) async throws -> LoopCycle? {
        let server = mac.server
        return try await server.enqueue { @Sendable in try server.loopStore.cycles(automation.id).last }
    }

    /// A request on `mac`'s extension socket, as a thread's pi sends it.
    private func ask(_ message: ExtensionMessage, on mac: D.Mac) async throws -> ExtensionReply {
        let path = mac.host.socketPath
        return try await Task.detached {
            let client = try ExtensionClient(path: path)
            defer { client.closeConnection() }
            try client.send(message)
            return try client.readReply()
        }.value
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
        ]), on: b) else { Issue.record("four suggestions were taken"); return }
        #expect(code == "invalid_report")
        let suggestions = [LoopSuggestion(id: "x", title: "Cache tax rates per region", impact: "p95 −80 ms"),
                           LoopSuggestion(id: "y", title: "Batch inventory lookups")]
        guard case .loopResult = try await ask(.loopSuggest(id: 2, agentID: suggest.id, suggestions: suggestions), on: b) else {
            Issue.record("the Suggest thread's report was refused"); return
        }
        guard case .loopResult = try await ask(.loopNote(id: 3, agentID: suggest.id, text: "Tax lookups dominate the trace."), on: b) else {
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
        guard case .loopResult = try await ask(.loopOptions(id: 4, agentID: solutions.id, options: options), on: b) else {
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
}
