import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// Real server mutations and host/controller boundaries. The stub only publishes the controller's
/// widget and acknowledges its immediate commands; automatic goal turns belong to pinned-pi tests.
@Suite("Goal server and queue", .integrationTimeLimit)
struct GoalServerTests {
    private struct Notice: Equatable, Sendable {
        let title: String
        let body: String
    }

    private func launch(_ host: ScratchServer) async throws -> PiAgent {
        let file = host.dir.appendingPathComponent("goal.json")
        try Data("null".utf8).write(to: file)
        host.server.setGoalsEnabled(true)
        let pi = try await PiAgent.launch(on: host, env: ["STUB_PI_GOAL_FILE": file.path, "SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1"])
        _ = try await pi.snapshot("the goal controller to serve") { $0.supportedActions.contains("goal") }
        return pi
    }

    @discardableResult
    private func publish(_ goal: NativeGoal?, to pi: PiAgent) async throws -> NativeThreadSnapshot {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try encoder.encode(goal).write(to: pi.host.dir.appendingPathComponent("goal.json"), options: .atomic)
        return try await pi.snapshot("the controller's goal widget") { $0.goal == goal }
    }

    private func goal(_ state: NativeGoalState, reason: String? = nil, evidence: String? = nil, summary: String? = nil) -> NativeGoal {
        NativeGoal(id: GoalProjectionTests.id, text: "PRIVATE_GOAL_TEXT", state: state, tokensUsed: 1234,
                   reason: reason, evidence: evidence, summary: summary)
    }

    private func start(_ pi: PiAgent) async throws -> NativeThreadSnapshot {
        _ = try await publish(goal(.working), to: pi)
        _ = try await pi.send("tools:1 build", from: try await pi.ready())
        return try await pi.snapshot("the running tool") { s in
            s.running && s.provisional.contains { $0.toolCallID == "call_q1" && $0.status == "running" }
        }
    }

    private func actions(_ pi: PiAgent) -> [String] {
        pi.stdin("prompt").compactMap { row in
            guard let text = row["message"] as? String, text.hasPrefix("/shepherd-goal "),
                  let value = try? JSONSerialization.jsonObject(with: Data(text.dropFirst("/shepherd-goal ".count).utf8)) as? [String: Any]
            else { return nil }
            let action = value["action"] as? String
            // Host experiment setup is not a queue/Stop/Steer lifecycle action.
            return action == "status" || action == "configure" ? nil : action
        }
    }

    private func prompts(_ pi: PiAgent) -> [String] {
        pi.stdin("prompt").compactMap { $0["message"] as? String }.filter { !$0.hasPrefix("/shepherd-goal ") }
    }

    /// A client from before Ready can't decode it: the host leaves a Ready goal out of its snapshots, and
    /// still sends every other goal, a resting one included (it reads as Working there).
    @Test func anOlderRemoteClientNeverReceivesAReadyGoal() async throws {
        let r = try RemoteHost()
        defer { r.stop() }
        let pi = try await launch(r.host)
        let current = try await r.typed()
        defer { current.disconnect() }
        let older = try await r.typed(capabilities: RemoteProtocol.clientCapabilities.filter { $0 != RemoteProtocol.nativeGoalReadyCapability })
        defer { older.disconnect() }
        func goals() async throws -> (current: NativeGoal?, older: NativeGoal?) {
            (try await current.nativeThread(agentID: pi.agent.id, request: .snapshot()).snapshotValue?.goal,
             try await older.nativeThread(agentID: pi.agent.id, request: .snapshot()).snapshotValue?.goal)
        }
        let ready = try await publish(NativeGoal(id: GoalProjectionTests.id, text: "", state: .ready), to: pi).goal
        try await eventually("the current client to read Ready") { try await goals().current == ready }
        #expect(try await goals().older == nil)
        var resting = goal(.working)
        resting.restingUntil = (Date().timeIntervalSince1970 + 600) * 1000
        resting.waitingFor = "CI on #482"
        try await publish(resting, to: pi)
        try await eventually("both clients to read the resting goal") {
            let both = try await goals()
            return both.current == resting && both.older == resting
        }
    }

    @Test func goalWidgetsUpdateLiveFleetStateAndNotifyOnlyWithSafeHumanMeta() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let notified = Locked(0)
        host.server.onNotify = { _, _, _ in notified.withValue { $0 += 1 } }
        let pi = try await launch(host)
        let notices = Locked<[Notice]>([])
        let banners = await MainActor.run {
            let banners = ThreadBanners(server: host.server, state: { host.server.state }, sink: .init(
                post: { banner in notices.withValue { $0.append(Notice(title: banner.subtitle ?? "", body: banner.body)) } },
                remove: { _ in }, isWatching: { _ in false }, notifyOnTurnFinished: { true }))
            banners.observeServer()
            return banners
        }
        defer { withExtendedLifetime(banners) {} }
        _ = try await publish(goal(.working), to: pi)
        let disk = try Data(contentsOf: host.stateURL)

        let needs = goal(.needsYou, reason: "permission needed \"PRIVATE_TOOL_QUOTE\" `PRIVATE_COMMAND`", evidence: "PRIVATE_EVIDENCE")
        _ = try await publish(needs, to: pi)
        try await eventually("the blocked goal and notification") {
            let agent = host.server.state.agents.first
            return agent?.goalState == "needsYou" && agent?.status == .blocked && agent?.waitingOn == needs.metaLabel
                && notices.current.count == 1
        }
        #expect(notices.current == [Notice(title: "Goal needs you", body: needs.notificationLabel)])
        #expect(host.server.state.agents.first?.waitingReason == nil)
        #expect(try Data(contentsOf: host.stateURL) == disk, "goal state and status are live, not persisted")

        // Accounting and diagnostic updates do not announce a second transition.
        var refreshed = needs
        refreshed.tokensUsed += 1
        refreshed.evidence = "DIFFERENT_PRIVATE_EVIDENCE"
        _ = try await publish(refreshed, to: pi)
        await drainMainQueue()
        #expect(notices.current.count == 1)

        for state in [NativeGoalState.paused, .working, .checking, .met] {
            let next = goal(state, reason: "PRIVATE_REASON", evidence: "PRIVATE_EVIDENCE", summary: "PRIVATE_CHECKER_SUMMARY")
            _ = try await publish(next, to: pi)
            try await eventually("the \(state) fleet state") {
                let agent = host.server.state.agents.first
                return agent?.goalState == state.rawValue && agent?.status == (next.isActive ? .working : .done)
                    && agent?.waitingOn == nil
            }
        }
        try await eventually("the goal met notification") { notices.current.count == 2 }
        #expect(notices.current.last == Notice(title: "Goal met", body: goal(.met, summary: "PRIVATE_CHECKER_SUMMARY").notificationLabel))
        await drainMainQueue()
        #expect(notices.current.count == 2, "one banner a goal event: no second notify, no Turn finished")
        #expect(notified.current == 0)
        #expect(notices.current.allSatisfy { !$0.body.contains("PRIVATE") && $0.body.utf16.count <= 80 })
        _ = try await publish(nil, to: pi)
        #expect(host.server.state.agents.first?.goalState == nil)
        #expect(host.server.state.agents.first?.waitingOn == nil)
    }

    /// The sidebar's goal mark is there from the first state after a launch, not only once the thread is opened. A
    /// working goal reads as paused, which is what its harness makes of it when the thread next starts.
    @Test(arguments: [(NativeGoalState.working, "paused"), (.needsYou, "needsYou"), (.paused, "paused"), (.met, "met")])
    func aRestartKeepsEveryGoalMarkBeforeItsThreadStarts(state: NativeGoalState, restored: String) async throws {
        let host = try ScratchServer.fresh()
        let pi = try await launch(host)
        _ = try await publish(goal(state), to: pi)
        try await eventually("the mark") { host.server.state.agents.first?.goalState == state.rawValue }
        host.stop(keepFiles: true)
        let next = try ScratchServer(dir: host.dir)
        defer { next.stop() }
        #expect(next.server.state.agents.first?.goalState == restored)
        // One that waited on the person still does, with its words, and holds no update.
        let waits = state == .needsYou
        #expect((next.server.state.agents.first?.status == .blocked) == waits)
        #expect(next.server.state.agents.first?.waitingOn == (waits ? goal(state).metaLabel : nil))
        #expect(await next.server.hostUpdateBlockReason() == nil)
        next.server.setGoalsEnabled(false)
        try await eventually("no mark with goals off") {
            let agent = next.server.state.agents.first
            return agent?.goalState == nil && agent?.status != .blocked && agent?.waitingOn == nil
        }
    }

    /// A host with no app that starts again watches the restored wait without posting it a second time.
    @Test func aRestoredGoalPostsNothingFromTheHostThatRestartedIt() async throws {
        let host = try ScratchServer.fresh()
        let pi = try await launch(host)
        _ = try await publish(goal(.needsYou), to: pi)
        try await eventually("the mark") { host.server.state.agents.first?.goalState == "needsYou" }
        host.stop(keepFiles: true)
        let next = try ScratchServer(dir: host.dir)
        defer { next.stop() }
        let asked = Locked<[ThreadAnnouncement]>([])
        let banners = await MainActor.run {
            var sink = ThreadBanners.Sink(post: { _ in }, remove: { _ in }, isWatching: { _ in true }, notifyOnTurnFinished: { true })
            sink.announce = { value in asked.withValue { $0.append(value) } }
            let banners = ThreadBanners(server: next.server, state: { next.server.state }, sink: sink)
            banners.observeServer()
            return banners
        }
        defer { withExtendedLifetime(banners) {} }
        try await next.server.addSpace(Space(name: "other", path: host.dir.path))
        await drainMainQueue()
        #expect(asked.current.isEmpty)
    }

    /// A restored goal's thread may hold no goal, and report its status before it says so: the wait's words go all the same.
    @Test func aRestoredGoalsWaitGoesAfterTheThreadsStatusReport() async throws {
        let host = try ScratchServer.fresh()
        let first = try await launch(host)
        _ = try await publish(goal(.needsYou), to: first)
        try await eventually("the mark") { host.server.state.agents.first?.goalState == "needsYou" }
        host.stop(keepFiles: true)
        let next = try ScratchServer(dir: host.dir)
        defer { next.stop() }
        next.server.setGoalsEnabled(true)
        let agent = try #require(next.server.state.agents.first)
        #expect(agent.status == .blocked && agent.waitingOn != nil)
        let client = try ExtensionClient(path: next.socketPath)
        defer { client.closeConnection() }
        try client.send(.setAgentStatus(agentID: agent.id, status: .idle))
        try await eventually("the idle report") { next.server.state.agents.first?.status == .idle }
        let file = host.dir.appendingPathComponent("goal.json")
        try Data("null".utf8).write(to: file)
        _ = try await next.server.createSession(params: CreateSessionParams(cwd: host.dir.path, command: StubPi.command, env: [
            "SHEPHERD_AGENT_ID": agent.id.rawValue, "STUB_PI_GOAL_FILE": file.path,
            "SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1",
        ], runtime: .rpc))
        try await eventually("the wait to go") {
            let agent = next.server.state.agents.first
            return agent?.goalState == nil && agent?.waitingOn == nil
        }
    }

    /// Goals switched off while a restored thread has a pi that has said nothing of its goal yet.
    @Test func switchingGoalsOffClearsAWaitItsStartingThreadHasNotReported() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        host.server.setGoalsEnabled(true)
        let pi = try await PiAgent.launch(on: host)
        _ = try await pi.ready()
        try await host.server.enqueue {
            host.server.store.updateLive {
                $0.agents[0].status = .blocked
                $0.agents[0].goalState = NativeGoalState.needsYou.rawValue
                $0.agents[0].goalWaitingOn = "Goal needs you"
                $0.agents[0].waitingOn = "Goal needs you"
            }
        }
        host.server.setGoalsEnabled(false)
        try await eventually("the wait to go") {
            let agent = host.server.state.agents.first
            return agent?.goalState == nil && agent?.waitingOn == nil && agent?.status != .blocked
        }
    }

    /// A card that comes and goes before the thread has read its goal leaves a restored wait its words.
    @Test func aRestoredWaitKeepsItsWordsWhileItsThreadHasNotReportedTheGoal() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        host.server.setGoalsEnabled(true)
        let pi = try await PiAgent.launch(on: host)
        _ = try await pi.ready()
        try await host.server.enqueue {
            host.server.store.updateLive {
                $0.agents[0].status = .blocked
                $0.agents[0].goalState = NativeGoalState.needsYou.rawValue
                $0.agents[0].goalWaitingOn = "Goal needs you"
                $0.agents[0].waitingOn = "Goal needs you"
            }
            host.server.applyAgentQuestion(agentID: pi.agent.id, question: nil)
        }
        #expect(host.server.state.agents.first?.waitingOn == "Goal needs you")
    }

    /// A respawned thread can report its goal before its pane is bound to it, and reports it only once.
    @Test(arguments: [NativeGoalState.paused, .needsYou])
    func aGoalSaidBeforeThePaneIsBoundStillMarksTheThread(state: NativeGoalState) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        host.server.setGoalsEnabled(true)
        let space = Space(name: "rpc", path: host.dir.path)
        try await host.server.addSpace(space)
        let pane = LeafPane(cwd: host.dir.path)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        let agent = Agent(name: "rpc", spaceID: space.id, tabID: tab.id, paneID: pane.id)
        try await host.server.addAgent(agent, withTab: tab)
        let file = host.dir.appendingPathComponent("goal.json")
        try JSONEncoder().encode(goal(state)).write(to: file)
        _ = try await host.server.createSession(params: CreateSessionParams(cwd: host.dir.path, command: StubPi.command, env: [
            "SHEPHERD_AGENT_ID": agent.id.rawValue, "STUB_PI_GOAL_FILE": file.path,
            "SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1",
        ], runtime: .rpc))
        try await eventually("the unbound thread's mark") { host.server.state.agents.first?.goalState == state.rawValue }
        #expect(host.server.state.agents.first?.status == (state == .needsYou ? .blocked : .idle))
    }

    @Test(arguments: [NativeGoalState.working, .checking])
    func activeGoalsKeepTheThreadWorkingBetweenTurns(state: NativeGoalState) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let callbacks = Callbacks(host.server)
        let pi = try await launch(host)
        let client = try ExtensionClient(path: host.socketPath)
        defer { client.closeConnection() }
        let snapshot = try await publish(goal(state), to: pi)
        #expect(!snapshot.running, "the goal is active without a pi turn")
        #expect(host.server.state.agents.first?.status == .working)
        await drainMainQueue()
        for (reported, expected) in [(AgentStatus.done, AgentStatus.working), (.idle, .working), (.blocked, .blocked), (.working, .working)] {
            let seen = callbacks.statuses.current.count
            try client.send(.setAgentStatus(agentID: pi.agent.id, status: reported))
            try await eventually("the \(reported) report during \(state)") { callbacks.statuses.current.count > seen }
            #expect(callbacks.statuses.current.last?.1 == expected)
            #expect(host.server.state.agents.first?.status == expected)
        }
        _ = try await publish(nil, to: pi)
        try client.send(.setAgentStatus(agentID: pi.agent.id, status: .idle))
        try await eventually("clearing the goal restores ordinary idle status") {
            host.server.state.agents.first?.status == .idle
        }
    }

    @Test(arguments: [false, true])
    func idleReportsPreserveABlockedGoalAndAChangedGoalClearsIt(clear: Bool) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let callbacks = Callbacks(host.server)
        let pi = try await launch(host)
        let client = try ExtensionClient(path: host.socketPath)
        defer { client.closeConnection() }
        _ = try await publish(goal(.needsYou, reason: "permission needed"), to: pi)
        for (reported, expected) in [(AgentStatus.done, AgentStatus.blocked), (.idle, .blocked), (.working, .working), (.done, .blocked)] {
            let seen = callbacks.statuses.current.count
            try client.send(.setAgentStatus(agentID: pi.agent.id, status: reported))
            try await eventually("the \(reported) report") { callbacks.statuses.current.count > seen }
            #expect(callbacks.statuses.current.last?.1 == expected)
            #expect(host.server.state.agents.first?.status == expected)
            #expect(host.server.state.agents.first?.waitingOn == "permission needed")
        }
        _ = try await publish(clear ? nil : goal(.paused), to: pi)
        #expect(host.server.state.agents.first?.goalState == (clear ? nil : "paused"))
        #expect(host.server.state.agents.first?.status == .done)
        #expect(host.server.state.agents.first?.waitingOn == nil)
        try client.send(.setAgentStatus(agentID: pi.agent.id, status: .idle))
        try await eventually("an idle report without a blocked goal") { host.server.state.agents.first?.status == .idle }
    }

    @Test func aGoalChangeKeepsAnOpenQuestionsTitleAndShortReason() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let callbacks = Callbacks(host.server)
        let pi = try await launch(host)
        let client = try ExtensionClient(path: host.socketPath)
        defer { client.closeConnection() }
        _ = try await publish(goal(.working), to: pi)
        _ = try await pi.send("ask-short", from: try await pi.ready())
        let question = try await pi.snapshot("the open question") { !$0.dialogs.isEmpty }
        try await eventually("the question's short reason") { host.server.state.agents.first?.waitingReason == "retention?" }
        for state in [NativeGoalState.working, .checking, .needsYou, .paused] {
            _ = try await publish(goal(state, reason: "decision needed"), to: pi)
            #expect(host.server.state.agents.first?.waitingOn == question.dialogs.first?.title)
            #expect(host.server.state.agents.first?.waitingReason == "retention?")
            #expect(host.server.state.agents.first?.status == .blocked)
            if state == .working || state == .checking {
                await drainMainQueue()
                let seen = callbacks.statuses.current.count
                try client.send(.setAgentStatus(agentID: pi.agent.id, status: .done))
                try await eventually("a settled report cannot hide the open goal question") {
                    callbacks.statuses.current.count > seen
                }
                #expect(callbacks.statuses.current.last?.1 == .blocked)
            }
        }
        _ = try await pi.request(.answer(expectedSessionID: question.piSessionID, generation: question.generation,
                                         operationID: UUID(), dialogID: question.dialogs[0].id, answer: .select(value: "30 days")))
        _ = try await pi.snapshot("the answered question") { !$0.running && $0.dialogs.isEmpty }
        #expect(host.server.state.agents.first?.waitingOn == nil)
    }

    @Test func queuedInputYieldsAndUnyieldsOnlyAfterThePendingPromptLands() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        let id = UUID()
        _ = try await pi.send("tools:0 hold-start next", operationID: id, from: running)
        try await eventually("yield to host input") { actions(pi) == ["yield"] }
        #expect(prompts(pi) == ["tools:1 build"], "the host still owns the input")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        await withCheckedContinuation { continuation in
            host.server.changes.captureQueue(pi.agent.id).async { continuation.resume(); release.wait() }
        }
        pi.finishTool(1)
        let captured = try await pi.snapshot("the queued input waiting for capture") { !$0.running }
        #expect(captured.queue?.items.map(\.id) == [id])
        #expect(actions(pi) == ["yield"], "no wake while host input is still waiting")
        release.signal()
        _ = try await pi.snapshot("the dispatched prompt still pending") { s in
            s.queue?.items.isEmpty == true && s.provisional.contains { $0.entryID == "pending:\(id.uuidString)" }
        }
        #expect(actions(pi) == ["yield"], "a pending dispatch still owns the yield")
        FileManager.default.createFile(atPath: host.dir.appendingPathComponent("start").path, contents: nil)
        let done = try await pi.snapshot("the queued input answered") { s in
            !s.running && s.queue?.items.isEmpty == true && s.messages.contains { $0.operationID == id }
        }
        try await eventually("unyield after delivery") { actions(pi) == ["yield", "unyield"] }
        #expect(prompts(pi) == ["tools:1 build", "tools:0 hold-start next"])
        #expect(done.messages.first { $0.operationID == id }?.origin?.parts?.map(\.id) == [id])
        #expect(done.provisional.isEmpty)
    }

    @Test func eachQueuedTurnYieldsAgainWhileAnotherOneAtATimeRowIsWaiting() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        _ = try await pi.queue(.setMode(mode: .oneAtATime), from: running)
        let first = UUID(), second = UUID()
        _ = try await pi.send("tools:1 first", operationID: first, from: running)
        _ = try await pi.send("tools:0 second", operationID: second, from: running)
        try await eventually("both queued messages to yield") { actions(pi) == ["yield", "yield"] }
        #expect(try await pi.snapshot().queue?.items.map(\.id) == [first, second])

        pi.finishTool(1)
        _ = try await pi.snapshot("A running with B still on the host") { s in
            s.running && s.queue?.items.map(\.id) == [second]
                && s.provisional.contains { $0.toolCallID == "call_q2" && $0.status == "running" }
        }
        // before_agent_start clears the runtime's yield. A must receive a fresh one while
        // B still waits, before A's tool finishes and its goal check can continue the worker.
        try await eventually("A to yield again before its goal check") { actions(pi) == ["yield", "yield", "yield"] }
        #expect(prompts(pi) == ["tools:1 build", "tools:1 first"])

        pi.finishTool(2)
        let done = try await pi.snapshot("both queued turns answered in order") { s in
            !s.running && s.queue?.items.isEmpty == true && s.messages.contains { $0.operationID == second }
                && s.messages.last?.role == "assistant"
        }
        try await eventually("the last queued turn to unyield") { actions(pi) == ["yield", "yield", "yield", "unyield"] }
        #expect(prompts(pi) == ["tools:1 build", "tools:1 first", "tools:0 second"])
        #expect(done.messages.filter { $0.operationID == first || $0.operationID == second }.map(\.operationID) == [first, second])
        #expect(done.messages.first { $0.operationID == first }?.origin?.parts?.map(\.id) == [first])
        #expect(done.messages.first { $0.operationID == second }?.origin?.parts?.map(\.id) == [second])
    }

    @Test(arguments: [false, true])
    func removingTheLastQueuedRowUnyieldsWithoutSendingDeletedInput(clear: Bool) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        let first = UUID(), last = UUID()
        _ = try await pi.send("tools:0 first", operationID: first, from: running)
        _ = try await pi.send("tools:0 last", operationID: last, from: running)
        _ = try await pi.queue(.delete(id: first), from: running)
        try await eventually("both yield requests") { actions(pi).count == 2 }
        #expect(actions(pi) == ["yield", "yield"], "a remaining row still owns the yield")
        _ = try await pi.queue(clear ? .clear : .delete(id: last), from: running)
        try await eventually("unyield when the last row disappears") { actions(pi) == ["yield", "yield", "unyield"] }
        #expect(try await pi.snapshot().queue?.items.isEmpty == true)
        #expect(prompts(pi) == ["tools:1 build"])
        // Undo creates host input again and must yield again, rather than resurrecting a stranded row.
        _ = try await pi.queue(.restore(ids: [last], index: 0), from: running)
        try await eventually("the restored row to yield") { actions(pi).last == "yield" && actions(pi).count == 4 }
        pi.finishTool(1)
        _ = try await pi.snapshot("the restored row answered") { !$0.running && $0.messages.contains { $0.operationID == last } }
        try await eventually("the restored row to release its yield") { actions(pi).count == 5 }
        #expect(actions(pi).last == "unyield")
        #expect(prompts(pi) == ["tools:1 build", "tools:0 last"])
    }

    @Test(arguments: ["/session-name report command consumed", "please refuse"])
    func aSteerThatLeavesNoPendingRowUnyields(text: String) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        let result = try await pi.send(text, delivery: .steer, from: running)
        #expect(result.failureCode == (text == "please refuse" ? "dispatch_failed" : nil))
        try await eventually("the consumed or refused steer to unyield") { actions(pi) == ["yield", "unyield"] }
        let stillRunning = try await pi.snapshot()
        #expect(stillRunning.running && stillRunning.queue?.items.isEmpty == true)
        try await host.server.enqueue {
            let thread = try #require(host.server.rpcThread(forAgent: pi.agent.id))
            #expect(thread.steersInFlight == 0 && thread.goalYieldGeneration == nil)
        }
        #expect(prompts(pi) == ["tools:1 build", text])
        pi.finishTool(1)
        _ = try await pi.snapshot("the original turn settled") { !$0.running }
        #expect(prompts(pi) == ["tools:1 build", text], "nothing is stranded or sent twice")
    }

    @Test func aSteeringRowKeepsTheGoalYieldUntilPiReadsIt() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        let id = UUID()
        _ = try await pi.send("tools:0 turn left", delivery: .steer, operationID: id, from: running)
        _ = try await pi.snapshot("pi's pending steer") { $0.queue?.items.first?.state == .steering }
        #expect(actions(pi) == ["yield"], "a pending steer still owns the yield")
        pi.finishTool(1)
        let done = try await pi.snapshot("the steer read and answered") { !$0.running && $0.messages.contains { $0.operationID == id } }
        try await eventually("the landed steer to unyield") { actions(pi) == ["yield", "unyield"] }
        #expect(done.messages.first { $0.operationID == id }?.origin == .steered)
        #expect(prompts(pi) == ["tools:1 build", "tools:0 turn left"])
    }

    @Test func aRefusedQueuedSteerKeepsYieldingUntilItsFallbackRowIsDeleted() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        let id = UUID()
        _ = try await pi.send("please refuse", operationID: id, from: running)
        _ = try await pi.queue(.steer(ids: [id]), from: running)
        _ = try await pi.snapshot("the steer refusal returned to the queue") { $0.queue?.items.first?.state == .queued && $0.queue?.notice != nil }
        #expect(actions(pi) == ["yield"])
        _ = try await pi.queue(.delete(id: id), from: running)
        try await eventually("the fallback's deletion to unyield") { actions(pi) == ["yield", "unyield"] }
    }

    @Test(arguments: [NativeGoalState.working, .checking])
    func stopPausesTheControllerBeforeClearingAndAbortingWithoutWakingTheGoal(state: NativeGoalState) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        _ = try await publish(goal(state), to: pi)
        let id = UUID()
        _ = try await pi.send("tools:0 waiting", operationID: id, from: running)
        _ = try await pi.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        let stopped = try await pi.snapshot("the stopped goal and paused queue") { !$0.running && $0.goal?.state == .paused && $0.queue?.paused == true }
        let rows = pi.stdin()
        let pause = try #require(rows.firstIndex { ($0["message"] as? String)?.contains("\"pause\"") == true })
        let clear = try #require(rows.firstIndex { $0["type"] as? String == "clear_queue" })
        let abort = try #require(rows.firstIndex { $0["type"] as? String == "abort" })
        #expect(pause < clear && clear < abort)
        #expect(stopped.queue?.items.map(\.id) == [id])
        _ = try await pi.queue(.delete(id: id), from: stopped)
        _ = try await pi.snapshot()
        #expect(actions(pi) == ["yield", "pause"])
        #expect(prompts(pi) == ["tools:1 build"])
    }

    /// Resuming a stopped goal ends the Stop: its run steps aside for what is queued, which then goes.
    @Test func aResumedGoalsRunSendsWhatIsQueuedDuringIt() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        _ = try await pi.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        let stopped = try await pi.snapshot("the stopped goal") { !$0.running && $0.goal?.state == .paused }
        let paused = try #require(stopped.goal)
        FileManager.default.createFile(atPath: host.dir.appendingPathComponent("goal-resume-run").path, contents: nil)
        #expect(try await pi.request(.goal(expectedSessionID: stopped.piSessionID, generation: stopped.generation, operationID: UUID(),
                                           action: .resume, expectedGoalID: paused.id, expectedGoalRevision: paused.revision,
                                           expectedGoalState: paused.state)).failureCode == nil)
        let resumed = try await pi.snapshot("the resumed goal's run") { s in
            s.running && s.goal?.state == .working && s.provisional.contains { $0.toolCallID == "call_q2" && $0.status == "running" }
        }
        let id = UUID()
        _ = try await pi.send("tools:0 after", operationID: id, from: resumed)
        try await eventually("the goal to step aside") { actions(pi).last == "yield" }
        #expect(try await pi.snapshot().queue?.paused == false)
        pi.finishTool(2)
        _ = try await pi.snapshot("the queued message to go") { s in
            !s.running && s.queue?.items.isEmpty == true && s.messages.contains { $0.operationID == id }
        }
        #expect(prompts(pi) == ["tools:1 build", "tools:0 after"])
    }

    /// A queue the Stop left paused cannot go, so the resumed goal keeps working instead of stepping aside for it.
    @Test func aResumedGoalDoesNotStepAsideForAPausedQueue() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        let first = UUID()
        _ = try await pi.send("tools:0 waiting", operationID: first, from: running)
        _ = try await pi.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
        let stopped = try await pi.snapshot("the stopped goal and paused queue") { !$0.running && $0.goal?.state == .paused && $0.queue?.paused == true }
        let paused = try #require(stopped.goal)
        FileManager.default.createFile(atPath: host.dir.appendingPathComponent("goal-resume-run").path, contents: nil)
        #expect(try await pi.request(.goal(expectedSessionID: stopped.piSessionID, generation: stopped.generation, operationID: UUID(),
                                           action: .resume, expectedGoalID: paused.id, expectedGoalRevision: paused.revision,
                                           expectedGoalState: paused.state)).failureCode == nil)
        let resumed = try await pi.snapshot("the resumed goal's run") { s in
            s.running && s.goal?.state == .working && s.provisional.contains { $0.toolCallID == "call_q2" && $0.status == "running" }
        }
        let second = UUID()
        _ = try await pi.send("tools:0 later", operationID: second, from: resumed)
        pi.finishTool(2)
        let done = try await pi.snapshot("the resumed run to end") { !$0.running }
        #expect(done.queue?.paused == true)
        #expect(done.queue?.items.map(\.id) == [first, second])
        #expect(actions(pi) == ["yield", "pause", "resume"])
        #expect(prompts(pi) == ["tools:1 build"])
    }

    @Test(arguments: [NativeGoalState.working, .checking], [false, true])
    func steerNowPausesTheControllerBeforeAbortAndStillDeliversTheUsersMessage(state: NativeGoalState, queued: Bool) async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        _ = try await publish(goal(state), to: pi)
        let id = UUID()
        #expect(try await pi.queue(.interrupt(ids: [UUID()]), from: running).failureCode == "queue_item_unavailable")
        #expect(actions(pi).isEmpty, "an unavailable row cannot pause the goal")
        if queued {
            _ = try await pi.send("tools:0 instead", operationID: id, from: running)
            _ = try await pi.queue(.interrupt(ids: [id]), from: running)
        } else {
            _ = try await pi.send("tools:0 instead", delivery: .interrupt, operationID: id, from: running)
        }
        let done = try await pi.snapshot("the interrupting message answered with a paused goal") { s in
            !s.running && s.goal?.state == .paused && s.queue?.items.isEmpty == true && s.messages.contains { $0.operationID == id }
        }
        let rows = pi.stdin()
        let interrupt = try #require(rows.firstIndex { ($0["message"] as? String)?.contains("\"interrupt\"") == true })
        let clear = try #require(rows.firstIndex { $0["type"] as? String == "clear_queue" })
        let abort = try #require(rows.firstIndex { $0["type"] as? String == "abort" })
        #expect(interrupt < clear && clear < abort)
        #expect(actions(pi) == (queued ? ["yield", "interrupt"] : ["interrupt"]))
        #expect(prompts(pi) == ["tools:1 build", "tools:0 instead"])
        let delivered = try #require(done.messages.first { $0.operationID == id })
        if queued { #expect(delivered.origin?.parts?.map(\.id) == [id]) }
        else { #expect(delivered.origin == nil) }
    }

    @Test func aSessionChangeDropsTheOldQueuesGoalYield() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await launch(host)
        let running = try await start(pi)
        _ = try await pi.send("newsession", from: running)
        pi.finishTool(1)
        let switched = try await pi.snapshot("the new session") { $0.generation != running.generation && $0.goal == nil }
        var next = goal(.working)
        next.id = UUID().uuidString
        _ = try await publish(next, to: pi)
        _ = try await pi.queue(.clear, from: switched)
        _ = try await pi.snapshot()
        #expect(actions(pi) == ["yield"], "the old session's yield cannot wake this goal")
        #expect(prompts(pi) == ["tools:1 build", "newsession"])
    }
}
