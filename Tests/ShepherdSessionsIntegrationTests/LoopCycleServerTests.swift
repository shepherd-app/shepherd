import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A request on a host's extension socket, as a thread's pi sends it; off the main actor, which the host may need to answer.
func ask(_ message: ExtensionMessage, socket path: String) async throws -> ExtensionReply {
    try await Task.detached {
        let client = try ExtensionClient(path: path)
        defer { client.closeConnection() }
        try client.send(message)
        return try client.readReply()
    }.value
}

extension AutomationHosting.Defaults {
    static let stub = AutomationHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                                 worktreeFetchBeforeCreate: false, projectsEnabled: false)
}

/// A Goal loop's cycle on a real server with no app: Run now starts a Suggest thread, its report
/// (and only its report) moves the cycle, a step that settles without one asks for a person, and a
/// pick from a client starts Build on its own worktree. Step threads run the stub pi; what their
/// pi would report is sent on the extension socket.
@Suite("Loop cycles on the server", .mainActorExclusive)
@MainActor
struct LoopCycleServerTests {
    private func serve(_ h: ScratchServer) {
        let hosting = h.server.headlessAutomationHosting(launch: { AgentLaunchSettings() }, defaults: { .stub })
        h.server.serveAutomations(hosting)
    }

    /// A goal loop on a scratch repository, served.
    private func goalLoop(on h: ScratchServer) async throws -> (Automation, URL) {
        try StubPi.installAsEngine()
        let repo = try makeScratchRepo()
        try await h.server.addSpace(Space(name: "acme-checkout", path: repo.path))
        let automation = Automation(name: "Checkout latency", prompt: "Make checkout fast.", cwd: repo.path,
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9")),
                                    loop: LoopSpec(goal: "p95 of checkout under 300 ms"))
        try await h.server.addAutomation(automation)
        serve(h)
        return (automation, repo)
    }

    private func step(_ step: LoopStep, of automation: Automation, on h: ScratchServer) -> Agent? {
        h.server.state.agents.last { $0.automationOrigin?.automationID == automation.id && $0.automationOrigin?.loopStep?.step == step }
    }

    private func cycle(_ automation: Automation, on h: ScratchServer) async throws -> LoopCycle {
        try #require(try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id).last })
    }

    private func launch(of id: AgentID) -> StubPi.Launch? {
        StubPi.launches().last { $0.env["SHEPHERD_AGENT_ID"] == id.rawValue }
    }

    @Test func runNowStartsSuggestAndOnlyItsReportMovesTheCycle() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await goalLoop(on: h)

        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        let cycle = try await cycle(automation, on: h)
        #expect(suggest.automationOrigin?.loopStep == LoopStepRef(cycleID: cycle.id, step: .suggest))
        #expect(suggest.name == "Checkout latency · Suggest · Cycle 1")
        #expect(cycle.number == 1 && cycle.phase == .suggesting && cycle.trigger == "Run now")
        try await eventuallyOnMain("its pi to launch") { launch(of: suggest.id) != nil }
        #expect(launch(of: suggest.id)?.env["SHEPHERD_LOOP_STEP"] == "\(automation.id.rawValue):\(cycle.id.uuidString):suggest")
        #expect(launch(of: suggest.id)?.env["SHEPHERD_AUTOMATION"] == "1")
        try await eventually("the step in the loop's runs") { @Sendable in
            await h.server.automationRuns(automation.id).contains { $0.agentID == suggest.id && $0.step == .suggest && $0.cycleID == cycle.id }
        }
        await #expect(throws: AgentStartFailure.self, "one cycle at a time before Pick") { try await h.server.startAutomation(automation.id) }

        // Another thread can't report for the cycle.
        let bystander = AgentID(rawValue: "bystander")
        let suggestions = [LoopSuggestion(id: "x", title: "Cache tax rates per region", impact: "p95 −80 ms"),
                           LoopSuggestion(id: "y", title: "Batch inventory lookups")]
        guard case .error(_, let code, _) = try await ask(.loopSuggest(id: 1, agentID: bystander, suggestions: suggestions), socket: h.socketPath) else {
            Issue.record("a thread that isn't a step was heard"); return
        }
        #expect(code == "not_a_step")
        #expect(try await self.cycle(automation, on: h).suggestions.isEmpty)

        guard case .loopResult = try await ask(.loopSuggest(id: 2, agentID: suggest.id, suggestions: suggestions), socket: h.socketPath) else {
            Issue.record("the Suggest thread's report was refused"); return
        }
        let suggested = try await self.cycle(automation, on: h)
        #expect(suggested.phase == .solving && suggested.suggestions.map(\.state) == [.exploring, .open])
        try await eventuallyOnMain("Solutions for the top suggestion") { step(.solutions, of: automation, on: h) != nil }
        #expect(step(.solutions, of: automation, on: h)?.automationOrigin?.loopStep?.suggestionID == "s1")

        // A report twice is not heard twice.
        guard case .error(_, let again, _) = try await ask(.loopSuggest(id: 3, agentID: suggest.id, suggestions: []), socket: h.socketPath) else {
            Issue.record("a second report was heard"); return
        }
        #expect(again == "step_over")
    }

    /// `shepherd-cli loop` (`LoopCommand`) over the host's local socket, as the app's executable runs it: `context` prints what a
    /// thread's `loop_read` gets, `list` what `loop_list` does, and `signal` lands in the loop's inbox, which its next Suggest reads.
    @Test func theCLIPrintsWhatLoopReadGetsAndDropsASignal() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await goalLoop(on: h)
        let socket = h.dir.appendingPathComponent("h.sock").path
        try h.server.startLocalListener(path: socket, tokenURL: h.dir.appendingPathComponent("remote-token"))
        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        guard case .loopResult = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [LoopSuggestion(id: "x", title: "Cache tax rates")]), socket: h.socketPath) else {
            Issue.record("the report was refused"); return
        }

        let (host, disconnect) = LoopCommand.host(socket: socket)
        defer { disconnect() }
        let json = try await LoopCommand.run(.context(loop: "Checkout latency", json: true), host: host)
        let printed = try JSONDecoder().decode(LoopCommand.LoopJSON.self, from: Data(json.utf8))
        guard case .loopResult(_, let loopRead) = try await ask(.loopRead(id: 2, agentID: AgentID(rawValue: "planner"), automationID: automation.id), socket: h.socketPath) else {
            Issue.record("loop_read was refused"); return
        }
        #expect(printed.context == loopRead)
        #expect(printed.cycle?.phase == .solving && printed.shape == "goal" && printed.id == automation.id.rawValue)
        guard case .loopResult(_, let loopList) = try await ask(.loopList(id: 3, agentID: AgentID(rawValue: "planner")), socket: h.socketPath) else {
            Issue.record("loop_list was refused"); return
        }
        #expect(try await LoopCommand.run(.list(json: false), host: host) == loopList)

        _ = try await LoopCommand.run(.signal(loop: automation.id.rawValue, name: "crash.log", text: "Checkout 500s since 09:12"), host: host)
        let server = h.server
        let inbox = await server.enqueueValue { @Sendable in server.loopStore.inbox(automation.id) }
        #expect(inbox.count == 1 && inbox.first?.name.hasSuffix("-crash-log.txt") == true && inbox.first?.text == "Checkout 500s since 09:12")
    }

    /// `loop_create`, `loop_pause` and `loop_read` from a thread; a step thread can't make loops.
    @Test func aThreadCreatesPausesAndReadsALoopAndAStepThreadCannotCreateOne() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, repo) = try await goalLoop(on: h)
        let thread = AgentID(rawValue: "planner")
        let settings = AutomationSettings(trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY")),
                                          loop: LoopSpec(goal: "Bugs reported in #support get a fix", mcpServers: ["slack"]))
        guard case .loopResult(_, let created) = try await ask(.createLoop(id: 1, agentID: thread, name: "Support bugs", prompt: "Fix reported bugs.",
                                                                      cwd: repo.path, enabled: true, settings: settings), socket: h.socketPath) else {
            Issue.record("the loop wasn't created"); return
        }
        let loop = try #require(h.server.state.automations.first { $0.name == "Support bugs" })
        #expect(loop.loop?.mcpServers == ["slack"] && created.contains(loop.id.rawValue))

        guard case .loopResult = try await ask(.updateLoop(id: 2, agentID: thread, automationID: loop.id, name: nil, prompt: nil, cwd: nil,
                                                     enabled: nil, settings: nil, paused: true), socket: h.socketPath) else {
            Issue.record("the loop wasn't paused"); return
        }
        #expect(await h.server.automationTriggers.status(of: loop).state == .paused)
        guard case .loopResult(_, let context) = try await ask(.loopRead(id: 3, agentID: thread, automationID: loop.id), socket: h.socketPath) else {
            Issue.record("the loop wasn't read"); return
        }
        #expect(context.contains("Bugs reported in #support get a fix") && context.contains("No cycles yet"))

        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        guard case .error(_, let code, _) = try await ask(.createLoop(id: 4, agentID: suggest.id, name: "More", prompt: "p", cwd: repo.path,
                                                             enabled: true, settings: nil), socket: h.socketPath) else {
            Issue.record("a step thread created a loop"); return
        }
        #expect(code == "loop_scope")
    }

    @Test func aStepThatSettlesWithoutItsReportFailsAndWaitsForAPerson() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await goalLoop(on: h)
        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))

        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentStatus(agentID: suggest.id, status: .working))
        try await eventuallyOnMain("the step to work") { h.server.state.agents.first { $0.id == suggest.id }?.status == .working }
        try reporter.send(.setAgentStatus(agentID: suggest.id, status: .done))
        try await eventually("the step to fail") { @Sendable in
            (try? await h.server.enqueue { try h.server.loopStore.cycles(automation.id).last })??.steps.first?.state == .failed
        }
        let cycle = try await cycle(automation, on: h)
        #expect(cycle.phase == .suggesting, "the cycle waits for Retry step or Stop")
        #expect(cycle.steps.first?.failure == "it ended without its report")
        let held = await h.server.loopHoldReason(automation)
        #expect(held?.contains("Cycle 1") == true, "new events wait while the cycle needs a person")
    }

    @Test func aPickFromAClientStartsBuildOnANewWorktree() async throws {
        let remote = try RemoteHost()
        defer { remote.stop() }
        let h = remote.host
        let (automation, repo) = try await goalLoop(on: h)
        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        _ = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [LoopSuggestion(id: "x", title: "Cache tax rates per region")]), socket: h.socketPath)
        try await eventuallyOnMain("the Solutions thread") { step(.solutions, of: automation, on: h) != nil }
        let solutions = try #require(step(.solutions, of: automation, on: h))
        let options = [LoopOption(id: "1", suggestionID: "", letter: "", title: "Redis cache"),
                       LoopOption(id: "2", suggestionID: "", letter: "", title: "In-memory LRU, 10 min TTL", recommended: true)]
        guard case .loopResult = try await ask(.loopOptions(id: 2, agentID: solutions.id, options: options), socket: h.socketPath) else {
            Issue.record("the options were refused"); return
        }
        let picking = try await cycle(automation, on: h)
        #expect(picking.phase == .picking && picking.options.map(\.id) == ["s1-a", "s1-b"])

        // A remote client's pick, on the revision it read.
        let client = try await remote.typed()
        defer { client.disconnect() }
        await #expect(throws: (any Error).self, "an outdated revision is refused") {
            try await client.automation(automation.id, request: .pick(cycleID: picking.id, revision: picking.revision - 1, optionID: "s1-b", text: nil))
        }
        try await client.automation(automation.id, request: .pick(cycleID: picking.id, revision: picking.revision, optionID: "s1-b", text: nil))
        try await eventuallyOnMain("the Build thread") { step(.build, of: automation, on: h) != nil }
        let build = try #require(step(.build, of: automation, on: h))
        let path = try #require(build.worktreePath)
        #expect(path != repo.path && FileManager.default.fileExists(atPath: path))
        #expect(build.worktreeBranch?.hasPrefix("automation/checkout-latency-c1-build-") == true)
        let built = try await cycle(automation, on: h)
        #expect(built.phase == .building && built.pick?.optionID == "s1-b" && built.pick?.by == .person)

        // Its pull request moves the cycle to review; the loop never merges it.
        h.server.loopPullRequestSeen(build.id, ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/checkout", number: 318), state: .open))
        try await eventually("the cycle to wait for review") { @Sendable in
            (try? await h.server.enqueue { try h.server.loopStore.cycles(automation.id).last })??.phase == .reviewing
        }
        #expect(try await cycle(automation, on: h).pullRequestURL == "https://github.com/acme/checkout/pull/318")
    }

    /// Threads at once holds for step threads: with one, a second Solutions waits for the first's report.
    @Test func stepThreadsWaitForTheLoopsThreadsAtOnce() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        try StubPi.installAsEngine()
        let repo = try makeScratchRepo()
        try await h.server.addSpace(Space(name: "acme-checkout", path: repo.path))
        var automation = Automation(name: "Checkout", prompt: "Make checkout better.", cwd: repo.path,
                                    trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9")),
                                    loop: LoopSpec(goal: "Checkout converts", explore: .all))
        automation.limits = AutomationLimits(maxConcurrent: 1, maxPerDay: 20)
        try await h.server.addAutomation(automation)
        serve(h)
        func solutions() -> [Agent] {
            h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id && $0.automationOrigin?.loopStep?.step == .solutions }
        }

        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("Suggest") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        _ = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [LoopSuggestion(id: "a", title: "Cache tax rates"),
                                                                              LoopSuggestion(id: "b", title: "Batch inventory lookups")]), socket: h.socketPath)
        try await eventuallyOnMain("the first Solutions") { !solutions().isEmpty }
        let recorded = try await cycle(automation, on: h)
        #expect(recorded.steps.filter { $0.step == .solutions && $0.state == .running }.count == 2, "both are the cycle's")
        // Decided on the server queue when both were recorded: one started, one waits for room.
        let waiting = await h.server.enqueueValue { @Sendable in h.server.loopRuntime.waitingSteps.map(\.suggestionID) }
        #expect(waiting == ["s2"])
        #expect(solutions().count == 1)

        let first = try #require(solutions().first)
        _ = try await ask(.loopOptions(id: 2, agentID: first.id, options: [LoopOption(id: "1", suggestionID: "", letter: "", title: "Redis"),
                                                                          LoopOption(id: "2", suggestionID: "", letter: "", title: "LRU")]), socket: h.socketPath)
        try await eventuallyOnMain("the second Solutions") { solutions().count == 2 }
        #expect(solutions().contains { $0.automationOrigin?.loopStep?.suggestionID == "s2" })
        let drained = await h.server.enqueueValue { @Sendable in h.server.loopRuntime.waitingSteps.isEmpty }
        #expect(drained)
    }

    /// A Run loop's thread (a watcher that saw something) signals a goal loop that starts on signals:
    /// the signal lands in its inbox and starts a cycle. The goal loop's own step can't signal.
    @Test func aRunLoopsThreadWakesAGoalLoopWithASignal() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        try StubPi.installAsEngine()
        let repo = try makeScratchRepo()
        try await h.server.addSpace(Space(name: "acme-checkout", path: repo.path))
        let goal = Automation(name: "Crash fixer", prompt: "Fix crashes people report.", cwd: repo.path,
                              loop: LoopSpec(goal: "Reported crashes get a fix", onSignal: true))
        let watcher = Automation(name: "Crash watcher", prompt: "Watch the crash feed.", cwd: repo.path,
                                 trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY")))
        try await h.server.addAutomation(goal)
        try await h.server.addAutomation(watcher)
        serve(h)
        try await h.server.startAutomation(watcher.id)
        try await eventuallyOnMain("the watcher's run") { h.server.state.agents.contains { $0.automationOrigin?.automationID == watcher.id } }
        let run = try #require(h.server.state.agents.first { $0.automationOrigin?.automationID == watcher.id })

        guard case .loopResult(_, let said) = try await ask(.loopSignal(id: 1, agentID: run.id, automationID: goal.id, name: "crash",
                                                                         text: "Checkout crashes on Safari when the cart is empty"), socket: h.socketPath) else {
            Issue.record("the run loop's signal was refused"); return
        }
        #expect(said == "Saved the signal; it starts the loop's next cycle when its limits allow.")
        try await eventuallyOnMain("the cycle it started") { step(.suggest, of: goal, on: h) != nil }
        #expect(try await cycle(goal, on: h).trigger == "Signal: crash")
        let inbox = await h.server.enqueueValue { @Sendable in h.server.loopStore.inbox(goal.id).map(\.text) }
        #expect(inbox == ["Checkout crashes on Safari when the cart is empty"])

        let suggest = try #require(step(.suggest, of: goal, on: h))
        guard case .error(_, let code, _) = try await ask(.loopSignal(id: 2, agentID: suggest.id, automationID: goal.id, name: nil, text: "again"), socket: h.socketPath) else {
            Issue.record("a goal loop's step signalled"); return
        }
        #expect(code == "loop_scope")
    }
}
