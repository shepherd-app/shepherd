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

/// The messages the stub pi logging to `log` was prompted with, without the goal policy the host sends every pi as it starts.
private func prompts(in log: URL) -> [String] {
    ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { line -> String? in
        let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        return object?["type"] as? String == "prompt" ? object?["message"] as? String : nil
    }.filter { !$0.hasPrefix(#"/shepherd-goal {"action":"configure","#) }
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

    /// A goal loop on a scratch repository, saved but not served.
    private func savedLoop(on h: ScratchServer, trigger: AutomationTrigger = .manual) async throws -> (Automation, URL) {
        try StubPi.installAsEngine()
        let repo = try makeScratchRepo()
        try await h.server.addSpace(Space(name: "acme-checkout", path: repo.path))
        let automation = Automation(name: "Checkout latency", prompt: "Make checkout fast.", cwd: repo.path,
                                    trigger: trigger,
                                    loop: LoopSpec(goal: "p95 of checkout under 300 ms"))
        try await h.server.addAutomation(automation)
        return (automation, repo)
    }

    /// A goal loop on a scratch repository, served.
    private func goalLoop(on h: ScratchServer) async throws -> (Automation, URL) {
        let saved = try await savedLoop(on: h, trigger: .schedule(AutomationSchedule(rrule: "FREQ=WEEKLY;BYDAY=MO;BYHOUR=9")))
        serve(h)
        return saved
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

    @Test func theClocksPassAfterTheMacSleptKeepsAStepRunning() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await goalLoop(on: h)
        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        await h.server.enqueueValue { @Sendable in h.server.tickLoops(now: Date().addingTimeInterval(10_800), asleep: 10_800) }
        #expect(try await cycle(automation, on: h).steps.map(\.state) == [.running])
    }

    /// A step that ends its turn to wait on background helpers isn't judged while they run. Once they end,
    /// a parent their report wakes goes on; one nothing wakes is judged then.
    @Test(arguments: [false, true]) func aStepWaitingOnHelpersIsJudgedOnlyAfterThem(wakes: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await goalLoop(on: h)
        h.server.setHelperGraceForTests(wakes ? .seconds(600) : .milliseconds(200))
        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        let server = h.server
        try await eventually("its opening turn to end") { @Sendable in
            await server.enqueueValue { server.rpcThread(forAgent: suggest.id).map { $0.actualTurnSettled && !$0.running } == true }
        }
        func status() -> AgentStatus? { h.server.state.agents.first { $0.id == suggest.id }?.status }
        func liveRuns() async -> Int { h.server.liveTriggeredRuns(automation.id, runs: await h.server.automationRuns(automation.id)).count }

        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentChildren(agentID: suggest.id, children: [ChildRun(runID: "helper", label: "Helper", state: "running")]))
        try reporter.send(.setAgentStatus(agentID: suggest.id, status: .working))
        try reporter.send(.setAgentStatus(agentID: suggest.id, status: .done))
        try await eventuallyOnMain("its turn to end") { status() == .done }
        #expect(try await cycle(automation, on: h).steps.first?.state == .running)
        #expect(await liveRuns() == 1)

        try reporter.send(.setAgentChildren(agentID: suggest.id, children: [ChildRun(runID: "helper", label: "Helper", state: "complete")]))
        if wakes {
            try await eventually("the helper to end") { @Sendable in
                await server.enqueueValue { server.rpcThread(forAgent: suggest.id)?.hasUnfinishedSubagents == false }
            }
            #expect(try await cycle(automation, on: h).steps.first?.state == .running, "the report that wakes it follows")
            try reporter.send(.setAgentStatus(agentID: suggest.id, status: .working))
            try await eventuallyOnMain("it to wake") { status() == .working }
            guard case .loopResult = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [LoopSuggestion(id: "x", title: "Cache tax rates")]), socket: h.socketPath) else {
                Issue.record("the report was refused"); return
            }
            #expect(try await cycle(automation, on: h).phase == .solving)
        } else {
            try await eventually("the step to fail") { @Sendable in
                (try? await server.enqueue { try server.loopStore.cycles(automation.id).last })??.steps.first?.state == .failed
            }
            #expect(try await cycle(automation, on: h).steps.first?.failure == "it ended without its report")
            #expect(await liveRuns() == 0)
        }
    }

    /// An update taken in place while a step waits on a helper: the next build still waits, then judges the step.
    @Test func aStepWaitingOnHelpersIsStillHeldInTheNextBuild() async throws {
        // In a process of its own: a server frozen for good would hold up the tests beside it.
        await #expect(processExitsWith: .success) {
            await HostHandoffTests.reported { try await LoopCycleServerTests.heldStepAcrossAHandOver() }
        }
    }

    private static func heldStepAcrossAHandOver() async throws {
        let tests = LoopCycleServerTests()
        let old = try ScratchServer.fresh()
        let (automation, _) = try await tests.goalLoop(on: old)
        try await old.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { tests.step(.suggest, of: automation, on: old) != nil }
        let suggest = try #require(tests.step(.suggest, of: automation, on: old))
        let before = old.server
        try await eventually("its opening turn to end") { @Sendable in
            await before.enqueueValue { before.rpcThread(forAgent: suggest.id).map { $0.actualTurnSettled && !$0.running } == true }
        }
        let reporter = try ExtensionClient(path: old.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentChildren(agentID: suggest.id, children: [ChildRun(runID: "helper", label: "Helper", state: "running")]))
        try reporter.send(.setAgentStatus(agentID: suggest.id, status: .working))
        try reporter.send(.setAgentStatus(agentID: suggest.id, status: .done))
        try await eventually("the step's settle to be held") { @Sendable in
            await before.enqueueValue { before.loopRuntime.heldSettles.contains(suggest.id) }
        }

        let next = try await HostHandoffTests.handOver(old, configure: { $0.setHelperGraceForTests(.milliseconds(200)) })
        defer { next.stop() }
        tests.serve(next)
        let after = next.server
        #expect(after.isWaitingOnHelpers(suggest.id))
        #expect(try await tests.cycle(automation, on: next).steps.first?.state == .running)

        try reporter.send(.setAgentChildren(agentID: suggest.id, children: [ChildRun(runID: "helper", label: "Helper", state: "complete")]))
        try await eventually("the step to be judged") { @Sendable in
            (try? await after.enqueue { try after.loopStore.cycles(automation.id).last })??.steps.first?.state == .failed
        }
        #expect(try await tests.cycle(automation, on: next).steps.first?.failure == "it ended without its report")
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
        // A held push for the pick is dropped once it is picked.
        let waits = await h.server.enqueueValue { @Sendable in Locked(h.server.pushNotifications.pickWaits(automation.id)) }
        #expect(await h.server.enqueueValue { @Sendable in waits.current() })
        try await client.automation(automation.id, request: .pick(cycleID: picking.id, revision: picking.revision, optionID: "s1-b", text: nil))
        #expect(await h.server.enqueueValue { @Sendable in !waits.current() })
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

    /// A lookup that failed as the Build turn ended, or after a restart, is asked again, not read as "no pull request".
    @Test func aFailedLookupDoesNotFailABuildOrDropItFromThePoll() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await goalLoop(on: h)
        let answer = Locked<Result<ThreadPullRequest?, URLError>>(.success(nil))
        var hosting = h.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookup = { _ in try answer.current.get() }
        let links = h.server.servePullRequestLinks(hosting)
        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        _ = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [LoopSuggestion(id: "x", title: "Cache tax rates")]), socket: h.socketPath)
        try await eventuallyOnMain("the Solutions thread") { step(.solutions, of: automation, on: h) != nil }
        let solutions = try #require(step(.solutions, of: automation, on: h))
        _ = try await ask(.loopOptions(id: 2, agentID: solutions.id, options: [LoopOption(id: "1", suggestionID: "", letter: "", title: "Redis"),
                                                                             LoopOption(id: "2", suggestionID: "", letter: "", title: "LRU")]), socket: h.socketPath)
        let picking = try await cycle(automation, on: h)
        try await h.server.enqueue { @Sendable in
            try h.server.loopControl(automation.id, cycleID: picking.id, revision: picking.revision, .pick(optionID: "s1-b", text: nil, by: .person))
        }
        try await eventuallyOnMain("the Build thread") { step(.build, of: automation, on: h) != nil }
        let build = try #require(step(.build, of: automation, on: h))
        // The poll has seen the thread before it has a pull request.
        await links.poll()

        answer.withValue { $0 = .failure(URLError(.notConnectedToInternet)) }
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentStatus(agentID: build.id, status: .working))
        try await eventuallyOnMain("Build to work") { h.server.state.agents.first { $0.id == build.id }?.status == .working }
        try reporter.send(.setAgentStatus(agentID: build.id, status: .done))
        try await eventually("the grace to start over") { @Sendable in
            await h.server.enqueueValue { (h.server.loopRuntime.buildSettled[build.id] ?? 0) > Date().timeIntervalSince1970 + 90 }
        }
        await h.server.enqueueValue { @Sendable in h.server.tickLoops(now: Date().addingTimeInterval(SessionServer.buildPullRequestGrace + 20)) }
        #expect(try await cycle(automation, on: h).steps.last?.state == .running)

        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/checkout", number: 318)
        answer.withValue { $0 = .success(ThreadPullRequest(ref: ref, state: .open)) }
        await links.poll()
        try await eventually("the cycle to wait for review") { @Sendable in
            (try? await h.server.enqueue { try h.server.loopStore.cycles(automation.id).last })??.phase == .reviewing
        }

        // A restarted host has no link, and its first lookup may fail too.
        links.forget(build.id)
        answer.withValue { $0 = .failure(URLError(.notConnectedToInternet)) }
        await links.poll()
        answer.withValue { $0 = .success(ThreadPullRequest(ref: ref, state: .merged)) }
        await links.poll()
        try await eventually("the merge to be seen") { @Sendable in
            (try? await h.server.enqueue { try h.server.loopStore.cycles(automation.id).last })??.prState == .merged
        }
    }

    /// No thread's link covers it, so the poll asks by the pull request's URL.
    @Test func thePollReadsALoopsPullRequestOnceItsBuildThreadIsGone() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await goalLoop(on: h)
        let url = "https://github.com/acme/checkout/pull/318"
        let stopped = LoopCycle(number: 1, startedAt: 100, phase: .stopped,
                                steps: [LoopStepRecord(step: .build, agentID: AgentID(), state: .done, startedAt: 100)],
                                pick: LoopPick(optionID: nil, text: "Cache it", by: .person, at: 100), pullRequestURL: url, prState: .open)
        try await h.server.enqueue { @Sendable in try h.server.loopStore.saveCycle(automation.id, stopped) }
        let asked = Locked<[String]>([])
        var hosting = h.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookupURL = { url, _ in
            asked.withValue { $0.append(url) }
            if asked.current.count == 1 { throw URLError(.notConnectedToInternet) }
            return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/checkout", number: 318), state: .merged)
        }
        let links = h.server.servePullRequestLinks(hosting)

        await links.poll()
        #expect(try await cycle(automation, on: h).prState == .open, "a failed lookup changes nothing")
        await links.poll()
        #expect(try await cycle(automation, on: h).prState == .merged)
        await links.poll()
        #expect(asked.current == [url, url], "a merged one isn't asked about again")
    }

    /// Exhausted automatic lookups are unavailability, not absence: while the budget rests the
    /// Build keeps its grace without asking again, and an explicit refresh still recovers it.
    @Test func anExhaustedBuildKeepsItsGraceWithoutAskingUntilExplicitRefresh() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await goalLoop(on: h)
        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        _ = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [LoopSuggestion(id: "x", title: "Cache tax rates")]), socket: h.socketPath)
        try await eventuallyOnMain("the Solutions thread") { step(.solutions, of: automation, on: h) != nil }
        let solutions = try #require(step(.solutions, of: automation, on: h))
        _ = try await ask(.loopOptions(id: 2, agentID: solutions.id, options: [LoopOption(id: "1", suggestionID: "", letter: "", title: "Redis"),
                                                                               LoopOption(id: "2", suggestionID: "", letter: "", title: "LRU")]), socket: h.socketPath)
        let picking = try await cycle(automation, on: h)
        try await h.server.enqueue { @Sendable in
            try h.server.loopControl(automation.id, cycleID: picking.id, revision: picking.revision, .pick(optionID: "s1-b", text: nil, by: .person))
        }
        try await eventuallyOnMain("the Build thread") { step(.build, of: automation, on: h) != nil }
        let build = try #require(step(.build, of: automation, on: h))
        let path = try #require(build.worktreePath)
        let answer = Locked<Result<ThreadPullRequest?, URLError>>(.failure(URLError(.notConnectedToInternet)))
        let calls = Locked(0)
        var hosting = h.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookup = { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            return try answer.current.get()
        }
        let links = h.server.servePullRequestLinks(hosting)
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentStatus(agentID: build.id, status: .working))
        try await eventuallyOnMain("Build to work") { h.server.state.agents.first { $0.id == build.id }?.status == .working }
        try reporter.send(.setAgentStatus(agentID: build.id, status: .done))
        try await eventually("the grace to start over") { @Sendable in
            await h.server.enqueueValue { (h.server.loopRuntime.buildSettled[build.id] ?? 0) > Date().timeIntervalSince1970 + 90 }
        }
        for _ in 0..<3 { await links.poll() }
        #expect(calls.withValue { $0 } == 4, "one turn-end ask and three polls exhaust the budget")
        let held = await h.server.enqueueValue { @Sendable in h.server.loopRuntime.buildSettled[build.id] ?? 0 }
        for _ in 0..<3 { await links.poll() }
        #expect(calls.withValue { $0 } == 4, "resting asks nothing more")
        let kept = await h.server.enqueueValue { @Sendable in h.server.loopRuntime.buildSettled[build.id] ?? 0 }
        #expect(kept > held, "resting holds the Build's grace instead of failing it")
        await h.server.enqueueValue { @Sendable in h.server.tickLoops(now: Date().addingTimeInterval(SessionServer.buildPullRequestGrace + 20)) }
        #expect(try await cycle(automation, on: h).steps.last?.state == .running, "unavailable is not absence")

        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/checkout", number: 318)
        answer.withValue { $0 = .success(ThreadPullRequest(ref: ref, state: .open)) }
        await links.refresh(build.id)
        try await eventually("the cycle to wait for review") { @Sendable in
            (try? await h.server.enqueue { try h.server.loopStore.cycles(automation.id).last })??.phase == .reviewing
        }
    }

    /// An authoritative absence still fails the Build past grace: only unavailability waits.
    @Test func anAuthoritativeAbsenceStillFailsABuildPastGrace() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await goalLoop(on: h)
        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        _ = try await ask(.loopSuggest(id: 1, agentID: suggest.id, suggestions: [LoopSuggestion(id: "x", title: "Cache tax rates")]), socket: h.socketPath)
        try await eventuallyOnMain("the Solutions thread") { step(.solutions, of: automation, on: h) != nil }
        let solutions = try #require(step(.solutions, of: automation, on: h))
        _ = try await ask(.loopOptions(id: 2, agentID: solutions.id, options: [LoopOption(id: "1", suggestionID: "", letter: "", title: "Redis"),
                                                                               LoopOption(id: "2", suggestionID: "", letter: "", title: "LRU")]), socket: h.socketPath)
        let picking = try await cycle(automation, on: h)
        try await h.server.enqueue { @Sendable in
            try h.server.loopControl(automation.id, cycleID: picking.id, revision: picking.revision, .pick(optionID: "s1-b", text: nil, by: .person))
        }
        try await eventuallyOnMain("the Build thread") { step(.build, of: automation, on: h) != nil }
        let build = try #require(step(.build, of: automation, on: h))
        let path = try #require(build.worktreePath)
        var hosting = h.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookup = { cwd in
            guard cwd == path else { return nil }
            return nil
        }
        let links = h.server.servePullRequestLinks(hosting)
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentStatus(agentID: build.id, status: .working))
        try reporter.send(.setAgentStatus(agentID: build.id, status: .done))
        try await eventuallyOnMain("Build to settle") { h.server.state.agents.first { $0.id == build.id }?.status == .done }
        await links.poll()
        await links.poll()
        await h.server.enqueueValue { @Sendable in h.server.tickLoops(now: Date().addingTimeInterval(SessionServer.buildPullRequestGrace + 20)) }
        #expect(try await cycle(automation, on: h).steps.last?.state == .failed)
        #expect(try await cycle(automation, on: h).steps.last?.failure == "it ended without opening a pull request")
    }

    private func stopCycle(_ cycle: LoopCycle, of automation: Automation, on h: ScratchServer) async throws {
        try await h.server.enqueue { @Sendable in
            try h.server.loopControl(automation.id, cycleID: cycle.id, revision: cycle.revision, .stop)
        }
    }

    @Test func aStopWhileAStepReadsItsMetricStartsNoThread() async throws {
        // The reading holds until the test lets it go.
        let reading = Locked(false), released = Locked(false)
        var source = ScratchServer.noGitHub
        source.readMetric = { _, _ throws(AutomationTriggers.SourceError) in
            reading.withValue { $0 = true }
            try? await eventually("the reading to be let go") { @Sendable in released.withValue { $0 } }
            return 412
        }
        let h = try ScratchServer(triggerSource: source)
        defer { h.stop() }
        defer { released.withValue { $0 = true } }
        try StubPi.installAsEngine()
        let repo = try makeScratchRepo()
        try await h.server.addSpace(Space(name: "acme-checkout", path: repo.path))
        let automation = Automation(name: "Checkout latency", prompt: "Make checkout fast.", cwd: repo.path,
                                    loop: LoopSpec(goal: "p95 of checkout under 300 ms",
                                                   metric: LoopMetricSpec(source: .command("bench"), unit: "ms", target: 300), onSlip: false))
        try await h.server.addAutomation(automation)
        serve(h)
        try await h.server.startAutomation(automation.id)
        try await eventually("the reading to start") { @Sendable in reading.withValue { $0 } }
        let first = try await cycle(automation, on: h)
        try await stopCycle(first, of: automation, on: h)
        released.withValue { $0 = true }
        try await eventually("the reading to land") { @Sendable in
            await h.server.enqueueValue { !h.server.loopStore.readings(automation.id).isEmpty }
        }

        // The next cycle's Suggest starts after the stopped one's would have.
        try await h.server.startAutomation(automation.id)
        let second = try await cycle(automation, on: h)
        try await eventuallyOnMain("cycle 2's Suggest") {
            h.server.state.agents.contains { $0.automationOrigin?.loopStep?.cycleID == second.id }
        }
        #expect(!h.server.state.agents.contains { $0.automationOrigin?.loopStep?.cycleID == first.id })
    }

    @Test func aMissingStepPinNeverCreatesACheckoutOrUsesTheLoopModel() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (original, repo) = try await goalLoop(on: h)
        var automation = original
        automation.model = "stub/model-a"
        let branch = "automation/missing-pin"
        let failure = await #expect(throws: AgentStartFailure.self) {
            try await h.server.startLoopThread(automation, prompt: "Suggest", name: nil, branch: branch,
                                               origin: AutomationOrigin(automationID: automation.id), model: "pi:stub/missing")
        }
        #expect(failure?.automationAdmission?.phase == .admissionFailed)
        #expect(try git(["branch", "--list", branch], in: repo).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: GitWorktree.destination(repo: repo.path, branch: branch)))
        #expect(h.server.state.agents.isEmpty)
    }

    @Test func retainedCheckoutAnnotatesOnlyTheAlreadyFailedAttempt() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, repo) = try await goalLoop(on: h)
        let branch = "automation/retained"
        let path = GitWorktree.destination(repo: repo.path, branch: branch)
        let server = h.server, previous = AgentID(), attempt = AgentID()
        let cycle = LoopCycle(number: 1, startedAt: 10, phase: .suggesting,
                              steps: [.init(step: .suggest, agentID: previous, state: .failed, startedAt: 10, failure: "Earlier"),
                                      .init(step: .suggest, agentID: attempt, startedAt: 20)])
        try await server.enqueue { @Sendable in try server.loopStore.saveCycle(automation.id, cycle) }
        var hosting = try #require(server.automationHosting)
        hosting.startAgent = { config in
            try await server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard, prepare: { _ in
                try Data("keep".utf8).write(to: URL(fileURLWithPath: path + "/keep"))
                throw AgentStartFailure(message: "Provisioning failed")
            })
        }
        server.automationHosting = hosting
        let origin = AutomationOrigin(automationID: automation.id, loopStep: LoopStepRef(cycleID: cycle.id, step: .suggest))
        await #expect(throws: RecordedAutomationFailure.self) {
            try await server.startLoopThread(automation, prompt: "Suggest", name: nil, branch: branch,
                                             origin: origin, reservedID: attempt)
        }
        let saved = try await self.cycle(automation, on: h)
        #expect(saved.steps[0] == cycle.steps[0])
        #expect(saved.steps[1].state == .failed && saved.steps[1].startup?.delivery == .notSent)
        #expect(saved.steps[1].failure == "Provisioning failed\nCleanup required: inspect branch \(branch) and checkout \(path).")
        #expect(FileManager.default.fileExists(atPath: path + "/keep"))
        #expect(try !git(["branch", "--list", branch], in: repo).isEmpty)
        #expect(await server.automationRuns(automation.id).count == 1)
    }

    @Test func provisioningThrowAfterCheckoutClosesOneRunAndRollsBack() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, repo) = try await goalLoop(on: h)
        let branch = "automation/provisioning"
        let server = h.server
        var hosting = try #require(server.automationHosting)
        hosting.startAgent = { config in
            try await server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard, prepare: { _ in
                throw AgentStartFailure(message: "Provisioning failed")
            })
        }
        server.automationHosting = hosting
        await #expect(throws: RecordedAutomationFailure.self) {
            try await server.startLoopThread(automation, prompt: "Suggest", name: nil, branch: branch,
                                             origin: AutomationOrigin(automationID: automation.id))
        }
        let runs = await server.automationRuns(automation.id)
        #expect(runs.count == 1 && runs.first?.result == .failed && runs.first?.failure == "Provisioning failed")
        #expect(server.state.agents.isEmpty)
        #expect(try git(["branch", "--list", branch], in: repo).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: GitWorktree.destination(repo: repo.path, branch: branch)))
    }

    @Test(arguments: ["clean", "dirty", "ignored", "committed", "shared", "locked", "replaced"])
    func lateAdmissionRefusalOnlyRollsBackItsOwnUnusedCheckout(_ use: String) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, repo) = try await goalLoop(on: h)
        let branch = "automation/late-refusal"
        let path = GitWorktree.destination(repo: repo.path, branch: branch)
        let checkout = URL(fileURLWithPath: path)
        let server = h.server
        var hosting = try #require(server.automationHosting)
        let start = hosting.startAgent
        hosting.startAgent = { config in
            #expect(config.launchEngine == .pi && config.requestedThinking == .low)
            #expect(config.worktreePath == path)
            switch use {
            case "dirty":
                try Data("keep".utf8).write(to: checkout.appendingPathComponent("README.md"))
            case "ignored":
                try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git/info"), withIntermediateDirectories: true)
                try "ignored.txt\n".write(to: repo.appendingPathComponent(".git/info/exclude"), atomically: true, encoding: .utf8)
                try Data("keep".utf8).write(to: checkout.appendingPathComponent("ignored.txt"))
            case "committed":
                try git(["commit", "--allow-empty", "-qm", "keep"], in: checkout)
            case "shared":
                try await server.addSpace(Space(name: "Other", path: path))
            case "locked":
                try git(["worktree", "lock", path], in: repo)
            case "replaced":
                try git(["worktree", "remove", "--", path], in: repo)
                try git(["worktree", "add", "-q", path, branch], in: repo)
            default: break
            }
            // The same pinned harness passed the real preflight but is now off.
            _ = server.harnessOffer.set(["pi": false])
            return try await start(config)
        }
        server.automationHosting = hosting
        let failure = await #expect(throws: AgentStartFailure.self) {
            try await server.startLoopThread(automation, prompt: "Suggest", name: nil, branch: branch,
                                             origin: AutomationOrigin(automationID: automation.id), model: "stub/model-a", thinking: .low)
        }
        #expect(failure?.automationAdmission?.recovery == .enableHarness)
        #expect(server.state.agents.isEmpty)
        #expect(failure?.message.contains("Cleanup required: inspect branch \(branch)") == (use != "clean"))
        #expect(FileManager.default.fileExists(atPath: path) == (use != "clean"))
        #expect(try git(["branch", "--list", branch], in: repo).isEmpty == (use == "clean"))
    }

    @Test func aStopWhileAStepsWorktreeIsMadeRemovesItAndStartsNoThread() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, repo) = try await goalLoop(on: h)
        // `git worktree add` holds in its hook until the test lets it go.
        let adding = h.dir.appendingPathComponent("adding"), release = h.dir.appendingPathComponent("release")
        defer { try? Data().write(to: release) }
        let hook = repo.appendingPathComponent(".git/hooks/post-checkout")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\ntouch '\(adding.path)'\nwhile [ ! -e '\(release.path)' ]; do sleep 0.05; done\n".utf8).write(to: hook)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)

        try await h.server.startAutomation(automation.id)
        try await eventually("the worktree to be under way") { @Sendable in FileManager.default.fileExists(atPath: adding.path) }
        #expect(try git(["branch", "--list", "automation/*"], in: repo).isEmpty == false)
        try await stopCycle(try await cycle(automation, on: h), of: automation, on: h)
        try Data().write(to: release)

        try await eventually("its branch to go") { @Sendable in try git(["branch", "--list", "automation/*"], in: repo).isEmpty }
        #expect(try git(["worktree", "list", "--porcelain"], in: repo).components(separatedBy: "\n").filter { $0.hasPrefix("worktree ") }.count == 1)
        #expect(step(.suggest, of: automation, on: h) == nil)
        #expect(try await cycle(automation, on: h).steps.map(\.state) == [.stopped])
    }

    /// A goal loop whose Suggest thread's pi waits for the file `boot`, with a person's note held behind the step's prompt.
    /// Its launch is over, so a Stop from here finds a thread that stays.
    private func heldStep(on h: ScratchServer, boot: URL, env: [String: String] = [:]) async throws -> (Automation, Agent, note: UUID) {
        let (automation, _) = try await savedLoop(on: h)
        var launch = AgentLaunchSettings()
        launch.childEnvironment = env.merging(["STUB_PI_STARTUP_GATE": boot.path]) { _, gate in gate }
        var hosting = h.server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub })
        let start = hosting.startAgent, started = Locked(false)
        hosting.startAgent = { config in
            let id = try await start(config)
            started.withValue { $0 = true }
            return id
        }
        h.server.serveAutomations(hosting)

        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread to have started") { started.withValue { $0 } }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        let note = UUID()
        let sent = try await h.server.nativeThread(agentID: suggest.id, request: .send(
            expectedSessionID: "", generation: "", operationID: note, text: "Check the tax cache too", delivery: .followUp))
        #expect(sent == .accepted(operationID: note), "held while pi starts")
        return (automation, suggest, note)
    }

    private func held(by agentID: AgentID, on h: ScratchServer) async -> [UUID] {
        await h.server.enqueueValue { @Sendable in h.server.rpcThread(forAgent: agentID)?.unreadOpeningPrompts.map(\.entry.id) ?? [] }
    }

    @Test func stopWithdrawsOpeningDuringRecoverySaveAndKeepsHumanNote() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let boot = h.dir.appendingPathComponent("boot"), log = h.dir.appendingPathComponent("inputs.jsonl")
        let (automation, suggest, note) = try await heldStep(on: h, boot: boot, env: ["STUB_PI_LOG": log.path])
        let server = h.server
        let save = Locked<((Bool) -> Void)?>(nil)
        try await server.enqueue { @Sendable in
            let thread = try #require(server.rpcThread(forAgent: suggest.id))
            thread.onPrepareRecovery = { _, _, _, done in save.withValue { $0 = done } }
        }
        try Data().write(to: boot)
        try await eventually("opening save in progress") { @Sendable in save.withValue { $0 != nil } }
        try await stopCycle(try await cycle(automation, on: h), of: automation, on: h)
        try await server.enqueue { @Sendable in
            let thread = try #require(server.rpcThread(forAgent: suggest.id))
            thread.onPrepareRecovery = nil
            let late = try #require(save.withValue { $0 })
            late(false)
            #expect(!thread.awaitingSaveRetry && thread.paused)
            #expect(thread.items.map(\.entry.id) == [note])
            #expect(thread.unreadOpeningPrompts.isEmpty)
        }
        #expect(prompts(in: log).isEmpty)
    }

    @Test func refusedRecoverySaveWithdrawsOnlyTheStepOpening() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let boot = h.dir.appendingPathComponent("boot"), log = h.dir.appendingPathComponent("inputs.jsonl")
        let (automation, suggest, note) = try await heldStep(on: h, boot: boot, env: ["STUB_PI_LOG": log.path])
        let server = h.server
        try await server.enqueue { @Sendable in
            let thread = try #require(server.rpcThread(forAgent: suggest.id))
            thread.onPrepareRecovery = { _, _, _, done in done(false) }
        }
        try Data().write(to: boot)
        try await eventually("bounded save retries to leave the human note paused", timeout: .seconds(20)) { @Sendable in
            await server.enqueueValue {
                guard let thread = server.rpcThread(forAgent: suggest.id) else { return false }
                return thread.paused && thread.items.map(\.entry.id) == [note]
            }
        }
        try await eventually("the step failure to be recorded") { @Sendable in
            await server.automationRuns(automation.id).last?.startup?.phase == .failed
        }
        try await server.enqueue { @Sendable in
            let thread = try #require(server.rpcThread(forAgent: suggest.id))
            thread.onPrepareRecovery = nil
            thread.paused = false
            thread.drainIfReady()
        }
        try await eventually("only the human note to be sent") { @Sendable in prompts(in: log).contains("Check the tax cache too") }
        #expect(prompts(in: log) == ["Check the tax cache too"])
    }

    @Test func handledCommandAfterWorkingDoesNotStartBuildGrace() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, repo) = try await goalLoop(on: h)
        let id = AgentID()
        let now = Date().timeIntervalSince1970
        let cycle = LoopCycle(number: 1, startedAt: now, phase: .building,
                              steps: [LoopStepRecord(step: .build, agentID: id, startedAt: now)])
        let server = h.server
        try await server.enqueue { @Sendable in try server.loopStore.saveCycle(automation.id, cycle) }
        let space = try #require(server.state.spaces.first { $0.path == repo.path })
        var config = automation.launchConfig(spaceID: space.id, cwd: repo.path, prompt: "/session-name info build", defaults: .stub)
        config.reservedAgentID = id
        config.automationOrigin = AutomationOrigin(automationID: automation.id, loopStep: LoopStepRef(cycleID: cycle.id, step: .build))
        let receipt = try await server.startNewAgentWithReceipt(config, launch: .init(), defaultServiceTier: .standard)
        let reporter = try ExtensionClient(path: h.socketPath)
        defer { reporter.closeConnection() }
        try reporter.send(.setAgentStatus(agentID: id, status: .working))
        try await eventuallyOnMain("Build working before the command receipt drains") {
            server.state.agents.first { $0.id == id }?.status == .working
        }
        server.followAutomationStartup(receipt, automation: automation)
        try await eventually("command handled") { @Sendable in
            await server.automationRuns(automation.id).last?.startup?.phase == .handled
        }
        #expect(await server.automationRuns(automation.id).last?.settledAt == nil)
        #expect(await server.enqueueValue { @Sendable in server.loopRuntime.buildSettled[id] == nil })
        try reporter.send(.setAgentStatus(agentID: id, status: .done))
        try await eventually("only completion starts the PR grace period") { @Sendable in
            await server.enqueueValue { server.loopRuntime.buildSettled[id] != nil }
        }
    }

    @Test func aStopWhileAStepsPiStartsTakesBackItsPrompt() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let boot = h.dir.appendingPathComponent("boot"), log = h.dir.appendingPathComponent("pi-stdin.jsonl")
        defer { try? Data().write(to: boot) }
        let (automation, suggest, note) = try await heldStep(on: h, boot: boot, env: ["STUB_PI_LOG": log.path])
        #expect(await held(by: suggest.id, on: h).count == 2)

        try await stopCycle(try await cycle(automation, on: h), of: automation, on: h)
        #expect(h.server.state.agents.contains { $0.id == suggest.id })
        #expect(await held(by: suggest.id, on: h) == [note], "what a person sent stays")

        try Data().write(to: boot)
        try await eventually("the note to reach pi") { @Sendable in prompts(in: log).contains("Check the tax cache too") }
        #expect(prompts(in: log) == ["Check the tax cache too"], "the step's prompt was held ahead of it")
    }

    /// The Stop lands before there is a thread, and a person sends to it before its start returns. The loop's folder is
    /// in no Space, so nothing here can name the checkout's repository from the thread.
    @Test func aStopBeforeAStepsThreadExistsStopsItOnceStartedAndKeepsWhatWasSent() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        try StubPi.installAsEngine()
        let repo = try makeScratchRepo()
        let automation = Automation(name: "Checkout latency", prompt: "Make checkout fast.", cwd: repo.path,
                                    loop: LoopSpec(goal: "p95 of checkout under 300 ms"))
        try await h.server.addAutomation(automation)
        let boot = h.dir.appendingPathComponent("boot"), log = h.dir.appendingPathComponent("pi-stdin.jsonl")
        defer { try? Data().write(to: boot) }
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path, "STUB_PI_STARTUP_GATE": boot.path]
        var hosting = h.server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub })
        let start = hosting.startAgent
        let starting = Locked(false), stopped = Locked(false), started = Locked(false), sent = Locked(false)
        defer {
            stopped.withValue { $0 = true }
            sent.withValue { $0 = true }
        }
        hosting.startAgent = { config in
            starting.withValue { $0 = true }
            try await eventually("the Stop") { @Sendable in stopped.withValue { $0 } }
            let id = try await start(config)
            started.withValue { $0 = true }
            try await eventually("the note to be sent") { @Sendable in sent.withValue { $0 } }
            return id
        }
        h.server.serveAutomations(hosting)

        try await h.server.startAutomation(automation.id)
        try await eventually("the start to be under way") { @Sendable in starting.withValue { $0 } }
        try await stopCycle(try await cycle(automation, on: h), of: automation, on: h)
        stopped.withValue { $0 = true }
        try await eventually("the thread to have started") { @Sendable in started.withValue { $0 } }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        let note = UUID()
        let reply = try await h.server.nativeThread(agentID: suggest.id, request: .send(
            expectedSessionID: "", generation: "", operationID: note, text: "Check the tax cache too", delivery: .followUp))
        #expect(reply == .accepted(operationID: note))
        sent.withValue { $0 = true }

        try await eventually("the step's prompt to be taken back") { @Sendable in
            await h.server.enqueueValue { h.server.rpcThread(forAgent: suggest.id)?.unreadOpeningPrompts.map(\.entry.id) == [note] }
        }
        try Data().write(to: boot)
        try await eventually("the note to reach pi") { @Sendable in prompts(in: log).contains("Check the tax cache too") }
        #expect(prompts(in: log) == ["Check the tax cache too"])
        #expect(h.server.state.agents.contains { $0.id == suggest.id })
    }

    @Test func aStopAfterAStepsPiExitedKeepsItsPromptFromRetry() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let boot = h.dir.appendingPathComponent("boot")
        defer { try? Data().write(to: boot) }
        let (automation, suggest, _) = try await heldStep(on: h, boot: boot, env: ["STUB_PI_STARTUP_EXIT": "1"])
        try Data().write(to: boot)
        try await eventually("its pi to have exited") { @Sendable in
            try await h.server.nativeThread(agentID: suggest.id, request: .snapshot()).snapshotValue?.startProblem != nil
        }
        try await stopCycle(try await cycle(automation, on: h), of: automation, on: h)

        let tab = try #require(h.server.state.tabs.first { $0.id == suggest.tabID })
        let paneID = try #require(suggest.paneID)
        let leaf = try #require(tab.layout.leaf(withID: paneID))
        let session = try #require(leaf.sessionID)
        let held = await h.server.enqueueValue { @Sendable [server = h.server] in server.heldIdentity(session) }
        let claim = try await h.server.authorizeAndBeginRetry(held, sessionID: session, agentID: suggest.id,
                                                            model: "anthropic/claude-sonnet-4-20250514")
        let (_, events) = AsyncStream<AgentStartupReceipt.Status>.makeStream()
        let startup = AgentStartup(opening: nil, events: events, waitsForBinding: true, retry: try #require(claim.retry))
        let log = h.dir.appendingPathComponent("retry.jsonl")
        let info = try await h.server.createSession(params: CreateSessionParams(
            cwd: leaf.cwd, command: StubPi.command, env: ["STUB_PI_LOG": log.path,
                "SHEPHERD_AGENT_ID": suggest.id.rawValue,
                "STUB_PI_REPORTED_THINKING": suggest.thinkingLevel?.rawValue ?? "off"], runtime: .rpc), startup: startup)
        try await h.server.updatePaneSession(tabID: tab.id, paneID: paneID, sessionID: info.id)
        try await eventually("the note to reach pi") { @Sendable in prompts(in: log).contains("Check the tax cache too") }
        #expect(prompts(in: log) == ["Check the tax cache too"], "the step's prompt was held ahead of it")
    }

    @Test func deletingALoopStopsItsRunningStep() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await savedLoop(on: h)
        let log = h.dir.appendingPathComponent("pi-stdin.jsonl")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path]
        h.server.serveAutomations(h.server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))

        try await h.server.startAutomation(automation.id)
        try await eventuallyOnMain("the Suggest thread") { step(.suggest, of: automation, on: h) != nil }
        let suggest = try #require(step(.suggest, of: automation, on: h))
        try await eventually("its pi to serve") { @Sendable in
            await h.server.enqueueValue { h.server.rpcThread(forAgent: suggest.id)?.isServable == true }
        }
        _ = await h.server.handleAutomationRequest(.delete(automationID: automation.id))

        #expect(h.server.state.automations.isEmpty)
        #expect(h.server.state.agents.contains { $0.id == suggest.id }, "its thread stays, as after Stop cycle")
        try await eventually("its turn to be stopped") { @Sendable in
            (try? String(contentsOf: log, encoding: .utf8))?.contains("\"abort\"") == true
        }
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

    /// A reviewed Retry step carries its delivery guard across delayed bootstrap and fails
    /// closed before dispatching the opening prompt if the host changed meanwhile.
    @Test func reviewedRetryStepChecksDeliveryGuardAtDelayedOpening() async throws {
        try StubPi.installAsEngine()
        let remote = try RemoteHost()
        defer { remote.stop() }
        let server = remote.server
        let repo = try makeScratchRepo()
        try await server.addSpace(Space(name: "acme-checkout", path: repo.path))
        let boot = remote.host.dir.appendingPathComponent("boot")
        let log = remote.host.dir.appendingPathComponent("retry-step-stdin.jsonl")
        defer { try? Data().write(to: boot) }
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_STARTUP_GATE": boot.path, "STUB_PI_LOG": log.path]
        server.serveAutomations(server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))

        let automation = Automation(name: "Checkout latency", prompt: "Make checkout fast.", cwd: repo.path,
                                    loop: LoopSpec(goal: "p95 under 300 ms"))
        try await server.addAutomation(automation)
        let failedAgent = AgentID()
        let now = Date().timeIntervalSince1970
        let initialCycle = LoopCycle(number: 1, revision: 2, startedAt: now, phase: .suggesting, steps: [
            LoopStepRecord(step: .suggest, agentID: failedAgent, state: .failed, startedAt: now, endedAt: now,
                           failure: "Timed out", startup: .init(phase: .failed, delivery: .uncertain))
        ])
        try await server.enqueue { @Sendable in try server.loopStore.saveCycle(automation.id, initialCycle) }

        let client = try await remote.typed()
        defer { client.disconnect() }
        let runs = try await client.automationRuns(automation.id)
        let review = try #require(AutomationDeliveryReview(
            key: .init(host: UUID(), automation: automation.id),
            request: .retryStep(cycleID: initialCycle.id, revision: initialCycle.revision, step: .suggest),
            automation: automation, runs: runs, record: LoopRecord(cycles: [initialCycle])))
        #expect(review.required)

        try await client.automation(automation.id, request: review.guardedRequest)
        try await eventuallyOnMain("retried step thread to bind its session") {
            guard let agent = server.state.agents.first(where: {
                $0.automationOrigin?.loopStep?.cycleID == initialCycle.id && $0.id != failedAgent
            }), let paneID = agent.paneID else { return false }
            return server.state.tabs.first { $0.id == agent.tabID }?.layout.leaf(withID: paneID)?.sessionID != nil
        }
        let retriedAgent = try #require(server.state.agents.first {
            $0.automationOrigin?.loopStep?.cycleID == initialCycle.id && $0.id != failedAgent
        })

        // Host edits the loop unseen by the client while the retried step is still in bootstrap.
        var edited = automation
        edited.prompt = "Changed prompt on host."
        try await server.updateAutomation(edited)
        try Data().write(to: boot)
        try await eventually("retried step opening to be refused by delivery guard") { @Sendable in
            let run = await server.automationRuns(automation.id).first { $0.agentID == retriedAgent.id }
            return run?.failure == AutomationDeliveryReview.changed
        }
        #expect(prompts(in: log).isEmpty, "stale reviewed step retry must not send its opening prompt")
    }

    /// A Stop or Delete landing after a schedule claim but before cycle creation must refuse
    /// the cycle: no fresh step thread and no opening prompt to pi. "run" is the positive
    /// control: the same launch uninterrupted creates both.
    @Test(arguments: ["stop", "delete", "run"])
    func stopDuringClaimedScheduledStartRefusesCycle(action: String) async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        try await stopDuringClaimedStart(
            action: action,
            trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3700) })
            })
    }

    /// Same as above for a GitHub claim: Stop or Delete between the labeled-issue claim and
    /// cycle creation refuses the cycle; the control creates it.
    @Test(arguments: ["stop", "delete", "run"])
    func stopDuringClaimedGitHubStartRefusesCycle(action: String) async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let at = t0.addingTimeInterval(115)
        let item = GitHubItem(repo: "acme/app", number: 1, isPullRequest: false, title: "Issue 1", body: "please fix",
                              url: "https://github.com/acme/app/issues/1", createdAt: t0,
                              author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: at,
                              events: [.init(id: "L1-\(Int(at.timeIntervalSince1970))", at: at,
                                             activity: .labeled(label: "shepherd", actor: "maintainer"))])
        try await stopDuringClaimedStart(
            action: action,
            trigger: .github([GitHubTrigger(events: [.issueLabeled], labels: ["shepherd"])]),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [item] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(120) })
            })
    }

    private func stopDuringClaimedStart(action: String, trigger: AutomationTrigger,
                                        prepare: (ScratchServer, Automation) async throws -> Void) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await savedLoop(on: h, trigger: trigger)
        let log = h.dir.appendingPathComponent("pi-stdin.jsonl")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path]
        h.server.serveAutomations(h.server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))
        try await prepare(h, automation)

        var reaches = 0
        var releases: [CheckedContinuation<Void, Never>] = []
        h.server.cycleStartGate = {
            reaches += 1
            await withCheckedContinuation { c in releases.append(c) }
        }
        let tick = Task { await h.server.automationTriggers.tick() }
        try await eventuallyOnMain("the claimed start to reach the gate") { !releases.isEmpty }
        if action == "stop" {
            let result = await h.server.handleAutomationRequest(.stop(automationID: automation.id))
            guard case .ok = result else { Issue.record("stop refused: \(result)"); return }
        } else if action == "delete" {
            let result = await h.server.handleAutomationRequest(.delete(automationID: automation.id))
            guard case .ok = result else { Issue.record("delete refused: \(result)"); return }
        }
        releases.forEach { $0.resume() }
        await tick.value
        h.server.cycleStartGate = nil
        #expect(reaches == 1, "one claim starts one cycle launch")

        let cycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        let steps = h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id }
        let launches = StubPi.launches().filter { $0.env["SHEPHERD_LOOP_STEP"]?.hasPrefix(automation.id.rawValue) == true }
        if action != "run" {
            #expect(cycles.isEmpty, "no cycle may be created after \(action)")
            #expect(steps.isEmpty, "no step thread may start after \(action)")
            #expect(launches.isEmpty, "no opening prompt may reach pi after \(action)")
        } else {
            try await eventuallyOnMain("the Suggest thread") { self.step(.suggest, of: automation, on: h) != nil }
            let suggest = try #require(self.step(.suggest, of: automation, on: h))
            #expect(cycles.count == 1 && cycles[0].phase == .suggesting)
            try await eventuallyOnMain("its pi to launch") { self.launch(of: suggest.id) != nil }
            try await eventually("the opening prompt to reach stub pi") { @Sendable in !prompts(in: log).isEmpty }
        }
    }

    /// A Stop completing before a claimed launch captures its fence must still refuse it: the
    /// claim's epoch predates the stop's pause even though the fence is fresh. Then resume plus
    /// the next schedule fires a legitimate later run. "run" is the control: it creates.
    @Test(arguments: ["stop", "run"])
    func stopBeforeFenceCaptureScheduledStartRefusesCycle(action: String) async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        try await stopBeforeCaptureStart(
            action: action,
            trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3700) })
            },
            refire: { h, automation in
                try await h.server.automationTriggers.resume(automation.id)
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(7300) })
                await h.server.automationTriggers.tick()
                let cycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
                #expect(cycles.count == 1 && cycles[0].trigger == "Scheduled run",
                        "a legitimate later run works after resume")
            })
    }

    /// Same as above for a GitHub claim: the dropped labeled-issue event never replays, and a
    /// later issue starts a fresh cycle after resume.
    @Test(arguments: ["stop", "run"])
    func stopBeforeFenceCaptureGitHubStartRefusesCycle(action: String) async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let at = t0.addingTimeInterval(115)
        let item = GitHubItem(repo: "acme/app", number: 1, isPullRequest: false, title: "Issue 1", body: "please fix",
                              url: "https://github.com/acme/app/issues/1", createdAt: t0,
                              author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: at,
                              events: [.init(id: "L1-\(Int(at.timeIntervalSince1970))", at: at,
                                             activity: .labeled(label: "shepherd", actor: "maintainer"))])
        let at2 = t0.addingTimeInterval(200)
        let item2 = GitHubItem(repo: "acme/app", number: 2, isPullRequest: false, title: "Issue 2", body: "also fix",
                               url: "https://github.com/acme/app/issues/2", createdAt: t0,
                               author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: at2,
                               events: [.init(id: "L2-\(Int(at2.timeIntervalSince1970))", at: at2,
                                              activity: .labeled(label: "shepherd", actor: "maintainer"))])
        try await stopBeforeCaptureStart(
            action: action,
            trigger: .github([GitHubTrigger(events: [.issueLabeled], labels: ["shepherd"])]),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [item] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(120) })
            },
            refire: { h, automation in
                try await h.server.automationTriggers.resume(automation.id)
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [item2] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(210) })
                await h.server.automationTriggers.tick()
                let cycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
                #expect(cycles.count == 1 && (cycles[0].trigger ?? "").contains("#2"),
                        "the dropped event never replays; a later issue starts a fresh cycle")
            })
    }

    private func stopBeforeCaptureStart(action: String, trigger: AutomationTrigger,
                                        prepare: (ScratchServer, Automation) async throws -> Void,
                                        refire: (ScratchServer, Automation) async throws -> Void) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await savedLoop(on: h, trigger: trigger)
        let log = h.dir.appendingPathComponent("pi-stdin.jsonl")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path]
        h.server.serveAutomations(h.server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))
        try await prepare(h, automation)

        var reaches = 0
        var releases: [CheckedContinuation<Void, Never>] = []
        h.server.triggeredStartGate = {
            reaches += 1
            await withCheckedContinuation { c in releases.append(c) }
        }
        let tick = Task { await h.server.automationTriggers.tick() }
        try await eventuallyOnMain("the claimed start to reach the pre-capture gate") { !releases.isEmpty }
        if action == "stop" {
            let result = await h.server.handleAutomationRequest(.stop(automationID: automation.id))
            guard case .ok = result else { Issue.record("stop refused: \(result)"); return }
        }
        releases.forEach { $0.resume() }
        await tick.value
        h.server.triggeredStartGate = nil
        #expect(reaches == 1, "one claim starts one cycle launch")

        let cycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        let steps = h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id }
        let launches = StubPi.launches().filter { $0.env["SHEPHERD_LOOP_STEP"]?.hasPrefix(automation.id.rawValue) == true }
        if action == "stop" {
            #expect(cycles.isEmpty, "no cycle may be created after stop")
            #expect(steps.isEmpty, "no step thread may start after stop")
            #expect(launches.isEmpty, "no opening prompt may reach pi after stop")
            #expect(prompts(in: log).isEmpty, "no opening prompt may be written after stop")
            // The dropped event never replays on a later tick.
            await h.server.automationTriggers.tick()
            let again = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
            #expect(again.isEmpty, "the refused launch must not replay")
            try await refire(h, automation)
        } else {
            try await eventuallyOnMain("the Suggest thread") { self.step(.suggest, of: automation, on: h) != nil }
            let suggest = try #require(self.step(.suggest, of: automation, on: h))
            #expect(cycles.count == 1 && cycles[0].phase == .suggesting)
            try await eventuallyOnMain("its pi to launch") { self.launch(of: suggest.id) != nil }
            try await eventually("the opening prompt to reach stub pi") { @Sendable in !prompts(in: log).isEmpty }
        }
    }

    /// A launch already past fence capture still refuses when it proceeds between Delete's cycle
    /// stop and its removal; a manual start admitted mid-delete refuses at entry. Then the delete
    /// completes and nothing replays.
    @Test func deleteDuringPendingScheduledStartRefusesCycle() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        try await deleteDuringPendingStart(
            trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3700) })
            })
    }

    /// Same as above for a GitHub claim.
    @Test func deleteDuringPendingGitHubStartRefusesCycle() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let at = t0.addingTimeInterval(115)
        let item = GitHubItem(repo: "acme/app", number: 1, isPullRequest: false, title: "Issue 1", body: "please fix",
                              url: "https://github.com/acme/app/issues/1", createdAt: t0,
                              author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: at,
                              events: [.init(id: "L1-\(Int(at.timeIntervalSince1970))", at: at,
                                             activity: .labeled(label: "shepherd", actor: "maintainer"))])
        try await deleteDuringPendingStart(
            trigger: .github([GitHubTrigger(events: [.issueLabeled], labels: ["shepherd"])]),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [item] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(120) })
            })
    }

    private func deleteDuringPendingStart(trigger: AutomationTrigger,
                                          prepare: (ScratchServer, Automation) async throws -> Void) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await savedLoop(on: h, trigger: trigger)
        let log = h.dir.appendingPathComponent("pi-stdin.jsonl")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path]
        h.server.serveAutomations(h.server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))
        try await prepare(h, automation)

        var reaches = 0
        var releases: [CheckedContinuation<Void, Never>] = []
        h.server.cycleStartGate = {
            reaches += 1
            await withCheckedContinuation { c in releases.append(c) }
        }
        let tick = Task { await h.server.automationTriggers.tick() }
        try await eventuallyOnMain("the claimed start to reach the gate") { !releases.isEmpty }

        var deleteReaches = 0
        var deleteReleases: [CheckedContinuation<Void, Never>] = []
        h.server.deleteRemovalGate = {
            deleteReaches += 1
            await withCheckedContinuation { c in deleteReleases.append(c) }
        }
        let delete = Task { await h.server.handleAutomationRequest(.delete(automationID: automation.id)) }
        try await eventuallyOnMain("the delete to pause before removal") { !deleteReleases.isEmpty }
        #expect(h.server.state.automations.contains(where: { $0.id == automation.id }),
                "the delete is still mid-flight, before removal")

        // The pending launch proceeds while deletion is paused: its fence predates the stop.
        releases.forEach { $0.resume() }
        await tick.value
        h.server.cycleStartGate = nil
        #expect(reaches == 1, "one claim starts one cycle launch")
        // A manual start admitted while the delete is in progress refuses at entry.
        await #expect(throws: AgentStartFailure.self) {
            try await h.server.startTriggeredRun(automation, events: [])
        }
        #expect(deleteReaches == 1, "the delete paused once before removal")
        #expect(h.server.state.automations.contains(where: { $0.id == automation.id }),
                "the delete is still paused before removal")

        let midCycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        let midSteps = h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id }
        let midLaunches = StubPi.launches().filter { $0.env["SHEPHERD_LOOP_STEP"]?.hasPrefix(automation.id.rawValue) == true }
        #expect(midCycles.isEmpty, "no cycle may be created mid-delete")
        #expect(midSteps.isEmpty, "no step thread may start mid-delete")
        #expect(midLaunches.isEmpty, "no opening prompt may reach pi mid-delete")

        deleteReleases.forEach { $0.resume() }
        let result = await delete.value
        h.server.deleteRemovalGate = nil
        guard case .ok = result else { Issue.record("delete refused: \(result)"); return }
        #expect(!h.server.state.automations.contains(where: { $0.id == automation.id }), "the delete completed")

        let cycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        let steps = h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id }
        let launches = StubPi.launches().filter { $0.env["SHEPHERD_LOOP_STEP"]?.hasPrefix(automation.id.rawValue) == true }
        #expect(cycles.isEmpty, "no cycle may be created after delete")
        #expect(steps.isEmpty, "no step thread may start after delete")
        #expect(launches.isEmpty, "no opening prompt may reach pi after delete")
        #expect(prompts(in: log).isEmpty, "no opening prompt may be written after delete")
        // Nothing replays on a later tick.
        await h.server.automationTriggers.tick()
        let again = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        #expect(again.isEmpty, "the refused launch must not replay")
    }

    /// A launch already admitted and holding its fence still refuses when it proceeds after
    /// Delete's cycles stop pass but before its stop: the stop pass invalidated in its turn.
    @Test func deleteBetweenStopPassAndStopScheduledStartRefusesCycle() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        try await deleteBetweenStopPassAndStopStart(
            trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3700) })
            })
    }

    /// Same as above for a GitHub claim.
    @Test func deleteBetweenStopPassAndStopGitHubStartRefusesCycle() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let at = t0.addingTimeInterval(115)
        let item = GitHubItem(repo: "acme/app", number: 1, isPullRequest: false, title: "Issue 1", body: "please fix",
                              url: "https://github.com/acme/app/issues/1", createdAt: t0,
                              author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: at,
                              events: [.init(id: "L1-\(Int(at.timeIntervalSince1970))", at: at,
                                             activity: .labeled(label: "shepherd", actor: "maintainer"))])
        try await deleteBetweenStopPassAndStopStart(
            trigger: .github([GitHubTrigger(events: [.issueLabeled], labels: ["shepherd"])]),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [item] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(120) })
            })
    }

    private func deleteBetweenStopPassAndStopStart(trigger: AutomationTrigger,
                                                  prepare: (ScratchServer, Automation) async throws -> Void) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await savedLoop(on: h, trigger: trigger)
        let log = h.dir.appendingPathComponent("pi-stdin.jsonl")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path]
        h.server.serveAutomations(h.server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))
        try await prepare(h, automation)

        var reaches = 0
        var releases: [CheckedContinuation<Void, Never>] = []
        h.server.cycleStartGate = {
            reaches += 1
            await withCheckedContinuation { c in releases.append(c) }
        }
        let tick = Task { await h.server.automationTriggers.tick() }
        try await eventuallyOnMain("the claimed start to reach the gate") { !releases.isEmpty }

        var stopReaches = 0
        var stopReleases: [CheckedContinuation<Void, Never>] = []
        h.server.deleteStopGate = {
            stopReaches += 1
            await withCheckedContinuation { c in stopReleases.append(c) }
        }
        let delete = Task { await h.server.handleAutomationRequest(.delete(automationID: automation.id)) }
        try await eventuallyOnMain("the delete to pause after its stop pass") { !stopReleases.isEmpty }
        #expect(h.server.state.automations.contains(where: { $0.id == automation.id }),
                "the delete is still mid-flight, before its stop")

        // The pending launch proceeds between the stop pass and the stop: its fence predates
        // the stop pass's invalidation.
        releases.forEach { $0.resume() }
        await tick.value
        h.server.cycleStartGate = nil
        #expect(reaches == 1, "one claim starts one cycle launch")
        #expect(stopReaches == 1, "the delete paused once after its stop pass")

        let midCycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        let midSteps = h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id }
        let midLaunches = StubPi.launches().filter { $0.env["SHEPHERD_LOOP_STEP"]?.hasPrefix(automation.id.rawValue) == true }
        #expect(midCycles.isEmpty, "no cycle may be created between the stop pass and the stop")
        #expect(midSteps.isEmpty, "no step thread may start between the stop pass and the stop")
        #expect(midLaunches.isEmpty, "no opening prompt may reach pi between the stop pass and the stop")

        stopReleases.forEach { $0.resume() }
        let result = await delete.value
        h.server.deleteStopGate = nil
        guard case .ok = result else { Issue.record("delete refused: \(result)"); return }
        #expect(!h.server.state.automations.contains(where: { $0.id == automation.id }), "the delete completed")

        let cycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        let launches = StubPi.launches().filter { $0.env["SHEPHERD_LOOP_STEP"]?.hasPrefix(automation.id.rawValue) == true }
        #expect(cycles.isEmpty, "no cycle may be created after delete")
        #expect(launches.isEmpty, "no opening prompt may reach pi after delete")
        #expect(prompts(in: log).isEmpty, "no opening prompt may be written after delete")
        // Nothing replays on a later tick.
        await h.server.automationTriggers.tick()
        let again = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        #expect(again.isEmpty, "the refused launch must not replay")
    }

    /// Overlapping Stop and Delete share the stopping flag by count: the Stop finishing first
    /// must not clear the Delete's admission block, and the flag empties when both finish.
    @Test func overlappingStopDeleteKeepsStoppingFlag() async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await savedLoop(on: h)
        h.server.serveAutomations(h.server.headlessAutomationHosting(launch: { AgentLaunchSettings() }, defaults: { .stub }))

        var stopReaches = 0
        var stopReleases: [CheckedContinuation<Void, Never>] = []
        h.server.deleteStopGate = {
            stopReaches += 1
            await withCheckedContinuation { c in stopReleases.append(c) }
        }
        let delete = Task { await h.server.handleAutomationRequest(.delete(automationID: automation.id)) }
        try await eventuallyOnMain("the delete to pause after its stop pass") { !stopReleases.isEmpty }
        #expect(h.server.stoppingAutomations[automation.id] == 1, "the delete holds the flag")

        let stop = await h.server.handleAutomationRequest(.stop(automationID: automation.id))
        guard case .ok = stop else { Issue.record("stop refused: \(stop)"); return }
        #expect(h.server.stoppingAutomations[automation.id] == 1,
                "the finished stop must not clear the delete's flag")
        do {
            try await h.server.startTriggeredRun(automation, events: [])
            Issue.record("a manual start was admitted mid-delete")
        } catch let failure as AgentStartFailure {
            #expect(failure.message == "the loop was stopped", "mid-delete starts refuse at entry")
        }

        stopReleases.forEach { $0.resume() }
        let result = await delete.value
        h.server.deleteStopGate = nil
        guard case .ok = result else { Issue.record("delete refused: \(result)"); return }
        #expect(h.server.stoppingAutomations.isEmpty, "the flag empties when both finish")
        #expect(!h.server.state.automations.contains(where: { $0.id == automation.id }), "the delete completed")
    }

    /// Pause can land after the trigger actor's epoch was checked but before the cycle reaches the server queue.
    @Test func loopUpdatePauseAfterClaimEpochRefusesScheduledCycleAndResumeDoesNotReplay() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        try await pauseBetweenClaimEpochAndBeginCycle(
            trigger: .schedule(AutomationSchedule(rrule: "FREQ=HOURLY;BYMINUTE=0")),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(3700) })
            })
    }

    /// GitHub claims use the same server fence, and their event does not replay after Resume.
    @Test func loopUpdatePauseAfterClaimEpochRefusesGitHubCycleAndResumeDoesNotReplay() async throws {
        let t0 = ISO8601DateFormatter().date(from: "2026-10-30T08:00:00Z")!
        let at = t0.addingTimeInterval(115)
        let item = GitHubItem(repo: "acme/app", number: 1, isPullRequest: false, title: "Issue 1", body: "please fix",
                              url: "https://github.com/acme/app/issues/1", createdAt: t0,
                              author: "stranger", association: "NONE", labels: ["shepherd"], headOID: nil, updatedAt: at,
                              events: [.init(id: "L1-\(Int(at.timeIntervalSince1970))", at: at,
                                             activity: .labeled(label: "shepherd", actor: "maintainer"))])
        try await pauseBetweenClaimEpochAndBeginCycle(
            trigger: .github([GitHubTrigger(events: [.issueLabeled], labels: ["shepherd"])]),
            prepare: { h, _ in
                await h.server.automationTriggers.setTestClock({ t0 })
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.tick()
                await h.server.automationTriggers.setTestSource(AutomationTriggers.Source(activity: { _, _ in [item] },
                                                                                     originRepo: { _ in "acme/app" }))
                await h.server.automationTriggers.setTestClock({ t0.addingTimeInterval(120) })
            })
    }

    private func pauseBetweenClaimEpochAndBeginCycle(trigger: AutomationTrigger,
                                                     prepare: (ScratchServer, Automation) async throws -> Void) async throws {
        try StubPi.installAsEngine()
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let (automation, _) = try await savedLoop(on: h, trigger: trigger)
        let log = h.dir.appendingPathComponent("pi-stdin.jsonl")
        var launch = AgentLaunchSettings()
        launch.childEnvironment = ["STUB_PI_LOG": log.path]
        h.server.serveAutomations(h.server.headlessAutomationHosting(launch: { [launch] in launch }, defaults: { .stub }))
        try await prepare(h, automation)

        var reaches = 0
        var releases: [CheckedContinuation<Void, Never>] = []
        h.server.cycleBeginGate = {
            reaches += 1
            await withCheckedContinuation { continuation in releases.append(continuation) }
        }
        defer {
            h.server.cycleBeginGate = nil
            releases.forEach { $0.resume() }
        }
        let tick = Task { await h.server.automationTriggers.tick() }
        try await eventuallyOnMain("the claimed start to snapshot its epoch") { !releases.isEmpty }

        guard case .loopResult = try await ask(.updateLoop(id: 1, agentID: AgentID(rawValue: "planner"), automationID: automation.id,
                                                           name: nil, prompt: nil, cwd: nil, enabled: nil, settings: nil, paused: true),
                                               socket: h.socketPath) else {
            Issue.record("loop_update Pause was refused")
            return
        }
        #expect(await h.server.automationTriggers.status(of: automation).state == .paused)
        #expect(h.server.stoppingAutomations[automation.id] == nil, "Pause releases its admission block after invalidation")

        releases.forEach { $0.resume() }
        releases.removeAll()
        await tick.value
        #expect(reaches == 1, "one claimed start reached the post-epoch gate")
        var cycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        var steps = h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id }
        var launches = StubPi.launches().filter { $0.env["SHEPHERD_LOOP_STEP"]?.hasPrefix(automation.id.rawValue) == true }
        #expect(cycles.isEmpty, "a pause after the epoch snapshot refuses cycle creation")
        #expect(steps.isEmpty && launches.isEmpty && prompts(in: log).isEmpty, "no step or opening prompt starts")

        guard case .loopResult = try await ask(.updateLoop(id: 2, agentID: AgentID(rawValue: "planner"), automationID: automation.id,
                                                           name: nil, prompt: nil, cwd: nil, enabled: nil, settings: nil, paused: false),
                                               socket: h.socketPath) else {
            Issue.record("loop_update Resume was refused")
            return
        }
        await h.server.automationTriggers.tick()
        cycles = try await h.server.enqueue { @Sendable in try h.server.loopStore.cycles(automation.id) }
        steps = h.server.state.agents.filter { $0.automationOrigin?.automationID == automation.id }
        launches = StubPi.launches().filter { $0.env["SHEPHERD_LOOP_STEP"]?.hasPrefix(automation.id.rawValue) == true }
        #expect(cycles.isEmpty, "Resume drops the claimed schedule or GitHub event")
        #expect(steps.isEmpty && launches.isEmpty && prompts(in: log).isEmpty, "the refused launch never replays")
    }
}
