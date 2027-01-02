import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// A host with no app posts threads' banners from the server's own reports
/// (`ThreadBanners.observeServer`), into a sink standing in for the Mac's notifications.
@Suite("Thread banners hosted by the server")
struct ThreadBannersTests {
    final class Setup: @unchecked Sendable {
        let pi: PiAgent
        let posted = Locked<[AgentBanner]>([])
        let removed = Locked<[String]>([])
        let watching = Locked(false)
        let spoken = Locked<[ThreadAnnouncement]>([])
        let banners: ThreadBanners

        init() async throws {
            pi = try await PiAgent.launch(on: try ScratchServer.fresh())
            let server = pi.server
            banners = await MainActor.run { [posted, removed, watching, spoken] in
                var sink = ThreadBanners.Sink(
                    post: { banner in posted.withValue { $0.append(banner) } },
                    remove: { ids in removed.withValue { $0.append(contentsOf: ids) } },
                    isWatching: { _ in watching.current },
                    notifyOnTurnFinished: { true })
                sink.announce = { value in spoken.withValue { $0.append(value) } }
                let banners = ThreadBanners(server: server, state: { server.state }, sink: sink)
                banners.observeServer()
                return banners
            }
        }

        func report(_ status: AgentStatus) async throws {
            let client = try ExtensionClient(path: pi.host.socketPath)
            try client.send(.setAgentStatus(agentID: pi.agent.id, status: status))
            try await eventually("the \(status) report") { self.pi.server.state.agents.first { $0.id == self.pi.agent.id }?.status == status }
        }

        func finishTurn() async throws {
            let ready = try await pi.ready()
            _ = try await pi.send("hello", from: ready)
            _ = try await pi.snapshot("the turn to settle") { !$0.running && $0.messages.count > ready.messages.count }
            try await report(.working)
            try await report(.done)
        }

        func stop() { pi.host.stop() }
    }

    @Test func aFinishedTurnPostsWithNoAppRunning() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.finishTurn()
        try await eventually("the turn finished banner") { !s.posted.current.isEmpty }
        let banner = try #require(s.posted.current.first)
        #expect(banner.subtitle == "Turn finished")
        #expect(banner.target == .agent(s.pi.agent.id))
        #expect(banner.title == s.pi.agent.name)
        #expect(banner.actions == [.review])
    }

    @Test(arguments: [true, false])
    func failedBannerOffersOnlyItsBoundContinuation(supported: Bool) async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, env: supported ? [:] : ["STUB_PI_RECOVERY_UNSUPPORTED": "1"])
        _ = try await pi.send("flaky", from: try await pi.ready())
        _ = try await pi.snapshot("settled failure") {
            !$0.running && $0.messages.last?.status == "error" && (!supported || $0.continuationCheckpoint != nil)
        }
        let posted = Locked<[AgentBanner]>([])
        let banners = try await MainActor.run {
            let banners = ThreadBanners(server: pi.server, state: { pi.server.state }, sink: .init(
                post: { banner in posted.withValue { $0.append(banner) } }, remove: { _ in },
                isWatching: { _ in false }, notifyOnTurnFinished: { true }))
            var agent = try #require(pi.server.state.agents.first { $0.id == pi.agent.id })
            agent.status = .done
            banners.status(agent, from: .working, failure: TurnFailure(message: "Interrupted"))
            return banners
        }
        try await eventually("the failed turn notification") { !posted.current.isEmpty }
        let banner = try #require(posted.current.first)
        #expect(banner.actions.map(\.title) == (supported ? ["Continue", "Open"] : ["Open"]))
        #expect((banner.recovery != nil) == supported)
        await banners.respond(pi.agent.id, action: .retry, question: nil, text: nil, recovery: banner.recovery)
        if supported {
            _ = try await pi.snapshot("the continuation") { !$0.running && $0.messages.last?.blocks.first?.text == "Recovered: flaky" }
            await banners.respond(pi.agent.id, action: .retry, question: nil, text: nil, recovery: banner.recovery)
        }
        #expect(pi.stdin("recover_checkpoint").count == (supported ? 1 : 0))
        #expect(pi.stdin("prompt").count == 1)
    }

    /// The report of a failed turn can come while the host still records the turn.
    @Test func aFailedBannerWaitsForItsCheckpoint() async throws {
        let host = try ScratchServer()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host)
        _ = try await pi.send("flaky", from: try await pi.ready())
        _ = try await pi.snapshot("settled failure") { !$0.running && $0.continuationCheckpoint != nil }
        try await pi.thread { $0.settleCapture = UUID() }
        let posted = Locked<[AgentBanner]>([])
        let banners = try await MainActor.run {
            let banners = ThreadBanners(server: pi.server, state: { pi.server.state }, sink: .init(
                post: { banner in posted.withValue { $0.append(banner) } }, remove: { _ in },
                isWatching: { _ in false }, notifyOnTurnFinished: { true }), request: { id, request in
                    let answer = try await pi.server.nativeThread(agentID: id, request: request)
                    // The recording ends once the banner has read the thread without its checkpoint.
                    try await pi.thread { @Sendable thread in thread.settleCapture = nil }
                    return answer
                })
            banners.checkpointDelay = defaultWaitTimeout
            var agent = try #require(pi.server.state.agents.first { $0.id == pi.agent.id })
            agent.status = .done
            banners.status(agent, from: .working, failure: TurnFailure(message: "Interrupted"))
            return banners
        }
        try await eventually("the failed turn notification") { !posted.current.isEmpty }
        #expect(posted.current.map { $0.actions.map(\.title) } == [["Continue", "Open"]])
        #expect(posted.current.first?.recovery != nil)
        withExtendedLifetime(banners) {}
    }

    /// A finished turn's banner goes when its thread is read on another device, starts again or is deleted.
    @Test func aTurnsBannerComesDownOnceItIsOldNews() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let status = AgentBanners.identifier("status", .agent(s.pi.agent.id))
        func takenDown() -> Int { s.removed.current.filter { $0 == status }.count }
        try await s.finishTurn()
        try await eventually("the turn finished banner") { s.posted.current.contains { $0.identifier == status } }

        var before = takenDown()
        let completed = try #require(s.pi.server.state.agents.first?.completedAt)
        try await s.pi.server.markCompletionSeen(s.pi.agent.id, upTo: completed)
        try await eventually("read elsewhere") { takenDown() == before + 1 }

        try await s.report(.working)
        try await s.report(.done)
        try await eventually("the next banner") { s.posted.current.filter { $0.identifier == status }.count == 2 }
        before = takenDown()
        try await s.report(.working)
        try await eventually("a new turn") { takenDown() == before + 1 }

        before = takenDown()
        await MainActor.run { s.banners.forget(s.pi.agent.id) }
        #expect(takenDown() == before + 1, "a deleted thread")
    }

    @Test func aWatchedThreadPostsNothing() async throws {
        let s = try await Setup()
        defer { s.stop() }
        s.watching.withValue { $0 = true }
        let ready = try await s.pi.ready()
        _ = try await s.pi.send("hello", from: ready)
        let settled = try await s.pi.snapshot("the turn to settle") { !$0.running && $0.messages.count > ready.messages.count }
        try await s.report(.working)
        try await s.report(.done)
        _ = try await s.pi.send("select", from: settled)
        try await eventually("the question to reach state") { s.pi.server.state.agents.first?.waitingOn == "Pick one" }
        // The notify tool's banner is always posted; it comes after the others, so once it is
        // in, nothing else was.
        let client = try ExtensionClient(path: s.pi.host.socketPath)
        try client.send(.notify(agentID: s.pi.agent.id, title: "CI passed", body: "PR #42 is green"))
        try await eventually("the notify banner") { !s.posted.current.isEmpty }
        try await drainMainQueue()
        #expect(s.posted.current.map(\.title) == ["CI passed"])
        #expect(s.posted.current.first?.body == "\(s.pi.agent.name)\nPR #42 is green")
        #expect(s.spoken.current.contains(.turnFinished))
        #expect(s.spoken.current.filter { $0 == .question("Pick one") }.count == 1)
    }

    @Test func aQuestionPostsItsChoicesAndAnAnswerTakesItDown() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let ready = try await s.pi.ready()
        _ = try await s.pi.send("select", from: ready)
        try await eventually("the question banner") { !s.posted.current.isEmpty }
        let banner = try #require(s.posted.current.first)
        #expect(banner.subtitle == "Question")
        #expect(banner.body == "Pick one")
        #expect(banner.actions.map(\.title) == ["Allow", "Deny"])
        let question = try #require(banner.question)

        // The banner's Allow, as the host answers it.
        await s.banners.respond(s.pi.agent.id, action: banner.actions[0], question: question, text: nil, recovery: nil)
        try await eventually("the banner to come down") {
            s.removed.current.contains(AgentBanners.identifier("question", .agent(s.pi.agent.id)))
        }
        #expect(s.posted.current.count == 1, "one question posts once")
    }

    /// A card answered with no run on leaves a finished thread finished as before: no newer completion, so one already
    /// seen stays seen, and no climb up Recents.
    @Test func aCardOutsideARunLeavesAFinishedThreadAsItWas() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.finishTurn()
        let before = try #require(s.pi.server.state.agents.first)
        try await s.pi.thread { thread in
            thread.handle(.extensionUIRequest(RPCExtensionUIRequest(id: "outside", method: "select", title: "Pick", options: ["Allow"])))
        }
        try await eventually("Needs you") { s.pi.server.state.agents.first?.status == .blocked }
        let asked = try await s.pi.snapshot("the card") { !$0.dialogs.isEmpty }
        _ = try await s.pi.request(.answer(expectedSessionID: asked.piSessionID, generation: asked.generation,
                                           operationID: UUID(), dialogID: asked.dialogs[0].id, answer: .select(value: "Allow")))
        try await eventually("out of Needs you") { s.pi.server.state.agents.first?.status != .blocked }
        let after = try #require(s.pi.server.state.agents.first)
        #expect(after.status == .done)
        #expect(after.completedAt == before.completedAt && after.lastActiveAt == before.lastActiveAt)
    }

    /// No asking tool opens a hook's card, so pi's status extension reports nothing of it: the open card itself puts
    /// the thread in Needs you, and answering it takes it out.
    @Test func anOpenCardPutsAPiThreadInNeedsYouAndAnAnswerTakesItOut() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let ready = try await s.pi.ready()
        _ = try await s.pi.send("select", from: ready)
        let asked = try await s.pi.snapshot("the card") { !$0.dialogs.isEmpty }
        try await eventually("Needs you") { s.pi.server.state.agents.first?.status == .blocked }
        _ = try await s.pi.request(.answer(expectedSessionID: asked.piSessionID, generation: asked.generation,
                                           operationID: UUID(), dialogID: asked.dialogs[0].id, answer: .select(value: "Allow")))
        _ = try await s.pi.snapshot("the answered card") { $0.dialogs.isEmpty }
        try await eventually("out of Needs you") { s.pi.server.state.agents.first?.status != .blocked }
    }

    @Test func orchestratorWorkerRoutineCompletionStaysQuietWhileFailureAndUserChatNotify() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let pi = try await PiAgent.launch(on: host, engine: .kestrel)
        let posted = Locked<[AgentBanner]>([])
        let banners = await MainActor.run {
            let banners = ThreadBanners(server: pi.server, state: { pi.server.state }, sink: .init(
                post: { banner in posted.withValue { $0.append(banner) } },
                remove: { _ in }, isWatching: { _ in false }, notifyOnTurnFinished: { true }))
            banners.observeServer()
            return banners
        }
        let leadID = AgentID()
        let workerID = pi.agent.id
        let spaceID = pi.agent.spaceID
        let now = Date()
        let pane = LeafPane(cwd: "/", agentID: leadID)
        let tab = Tab(spaceID: spaceID, order: 1, layout: .leaf(pane))
        try await pi.server.commitStateOffQueue { state in
            var lead = OrchestratorLead()
            let w1 = try lead.add(.init(title: "Task", brief: "Do it", spaceID: spaceID), at: now)
            _ = lead.claim(w1, thread: workerID, branch: "task", at: now)
            _ = lead.started(w1, thread: workerID, model: nil)
            var owner = Agent(id: leadID, name: "Lead", spaceID: spaceID, tabID: tab.id, paneID: pane.id)
            owner.orchestrator = lead
            state.tabs.append(tab)
            state.agents.append(owner)
            if let i = state.agents.firstIndex(where: { $0.id == workerID }) {
                var starter = StartedBy(agentID: leadID, agentTitle: "Lead", at: 1000, depth: 1)
                starter.orchestratorWork = w1
                state.agents[i].startedBy = starter
            }
        }
        // Routine worker turn delivered by the lead (agentMessage) stays quiet.
        let ready = try await pi.ready()
        let framed = AgentMessageFraming.framedMessage(from: "Lead", senderID: leadID.rawValue, "hello")
        #expect(await pi.server.pushMessage(toAgent: workerID, text: framed.text, agentMessage: framed.agent))
        let afterLead = try await pi.snapshot("the lead turn to settle") { !$0.running && $0.messages.count > ready.messages.count }
        await MainActor.run {
            var worker = pi.server.state.agents.first { $0.id == workerID }!
            worker.status = .done
            banners.status(worker, from: .working, failure: nil)
        }
        try await Task.sleep(for: .milliseconds(250))
        #expect(posted.current.isEmpty, "routine worker turn should not post a banner")

        // Genuine failure on the worker ALWAYS posts.
        await MainActor.run {
            var failed = pi.server.state.agents.first { $0.id == workerID }!
            failed.status = .done
            banners.status(failed, from: .working, failure: TurnFailure(message: "Build crashed"))
        }
        try await eventually("genuine worker failure banner") {
            posted.current.contains { $0.subtitle == "Turn failed" }
        }

        // Direct user chat in the worker thread ALWAYS posts.
        _ = try await pi.send("Explain line 42", from: afterLead)
        _ = try await pi.snapshot("the user turn to settle") { !$0.running && $0.messages.count > afterLead.messages.count }
        await MainActor.run {
            var worker = pi.server.state.agents.first { $0.id == workerID }!
            worker.status = .done
            banners.status(worker, from: .working, failure: nil)
        }
        try await eventually("direct user chat banner") {
            posted.current.contains { $0.subtitle == "Turn finished" }
        }
        withExtendedLifetime(banners) {}
    }

    @Test func delayedConfirmedMergePostsOnceWithActivePeersAndWorkingViewDoesNotConsume() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let leadID = s.pi.agent.id
        let spaceID = s.pi.agent.spaceID
        let w1Thread = AgentID(), w2Thread = AgentID()
        let now = Date()
        try await s.pi.server.commitStateOffQueue { state in
            var lead = OrchestratorLead()
            let w1 = try lead.add(.init(title: "Shipped", brief: "Code", kind: .change, spaceID: spaceID), at: now)
            let w2 = try lead.add(.init(title: "ActivePeer", brief: "Code", kind: .change, spaceID: spaceID), at: now)
            _ = lead.claim(w1, thread: w1Thread, branch: "b1", at: now)
            _ = lead.started(w1, thread: w1Thread, model: nil)
            lead.turnEnded(w1Thread, text: "PR #77", pullRequest: .init(number: 77, url: "u77", merged: false, head: "abc"), at: now)
            _ = lead.claim(w2, thread: w2Thread, branch: "b2", at: now)
            _ = lead.started(w2, thread: w2Thread, model: nil)
            if let i = state.agents.firstIndex(where: { $0.id == leadID }) {
                state.agents[i].orchestrator = lead
                state.agents[i].status = .working
            }
        }

        // Briefly viewing the lead while it is working must not consume the delayed merge once it lands.
        await MainActor.run { s.banners.shown(leadID) }

        // Lead rests while W2 is still active, then GitHub confirms W1 merged with no future lead turn.
        let mergedAt = now.addingTimeInterval(10)
        try await s.pi.server.commitStateOffQueue { state in
            guard let i = state.agents.firstIndex(where: { $0.id == leadID }),
                  var lead = state.agents[i].orchestrator else { return }
            state.agents[i].status = .done
            _ = lead.pullRequestSeen(w1Thread, .init(number: 77, url: "u77", merged: true, head: "abc"), at: mergedAt)
            state.agents[i].orchestrator = lead
        }

        try await eventually("delayed confirmed merge banner") {
            s.posted.current.contains { $0.body.contains("Merged W1 Shipped (PR #77)") }
        }
        let countAfterFirst = s.posted.current.filter { $0.body.contains("Merged W1 Shipped (PR #77)") }.count
        #expect(countAfterFirst == 1)

        // Another state adoption must not re-post the already-delivered merge.
        await MainActor.run { s.banners.questions() }
        try await Task.sleep(for: .milliseconds(150))
        #expect(s.posted.current.filter { $0.body.contains("Merged W1 Shipped (PR #77)") }.count == 1)
    }
}
