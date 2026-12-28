import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

extension Fixture {
    /// A persisted reviewer assignment; no desk is running yet.
    static func interruptedReviewer(_ reader: Agent, on server: SessionServer) async throws -> (owner: AgentID, target: AgentID) {
        let space = try #require(server.state.spaces.first { $0.id == reader.spaceID })
        var owner = Fixture.agent(in: space, name: "Lead")
        let author = Fixture.agent(in: space, name: "Author")
        try await server.addAgent(author.agent, withTab: author.tab)
        let target = author.agent.id, now = Date()
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Change", brief: "Make", spaceID: space.id), at: now)
        _ = lead.claim(1, thread: target, branch: "feature", at: now)
        _ = lead.started(1, thread: target, model: nil)
        lead.turnEnded(target, text: "Done", pullRequest: .init(number: 1, url: "a", merged: false, head: "abc"), at: now)
        try lead.add(.init(title: "Read", brief: "Review", spaceID: space.id, reviews: 1), at: now)
        _ = lead.claim(2, thread: reader.id, branch: "review", at: now)
        _ = lead.started(2, thread: reader.id, model: nil)
        lead.work[1].continuation = .init(operation: UUID(), conversation: reader.effectivePiSessionID)
        owner.agent.orchestrator = lead
        try await server.addAgent(owner.agent, withTab: owner.tab)
        return (owner.agent.id, target)
    }

    static func changeReview(_ change: String, owner: AgentID, target: AgentID, on server: SessionServer) async throws {
        let now = Date()
        try await server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == owner }) else { throw SessionServerError.noSuchAgent(owner) }
            if change == "stop" {
                _ = state.agents[index].orchestrator?.stop(at: now)
            } else {
                let pr = OrchestratorPullRequest(number: 1, url: "a", merged: false, head: change == "head" ? "def" : "abc", checks: .passed,
                                                 availability: change == "closed" ? .closed : .open)
                _ = state.agents[index].orchestrator?.pullRequestSeen(target, pr, at: now)
            }
        }
    }
}

private final class RestartPreparationGate: @unchecked Sendable {
    // Scratch server queue owned.
    var pending: (() -> Void)?
}

@Suite("Durable ordinary agent recovery", .integrationTimeLimit)
struct AgentRecoveryTests {
    private func store(_ host: ScratchServer) -> AgentRecoveryStore {
        AgentRecoveryStore(directory: host.dir.appendingPathComponent("agent-recovery"))
    }

    /// Copies only the durable files, before any shutdown: the snapshot gets no graceful-quit callbacks.
    private func crashCopy(of h: ScratchServer) throws -> URL {
        let directory = try makeScratchDirectory("recover")
        try FileManager.default.copyItem(at: h.stateURL, to: directory.appendingPathComponent("state.json"))
        try FileManager.default.copyItem(at: h.dir.appendingPathComponent("agent-recovery"),
                                        to: directory.appendingPathComponent("agent-recovery"))
        return directory
    }

    /// An idle pi whose saved checkpoint says a turn was running, and the server started again over its files.
    private func restartedMidTurn(background: String? = nil) async throws -> (pi: PiAgent, restarted: ScratchServer) {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.ready()
        h.stop(keepFiles: true)
        try store(h).save(.init(sessionID: "stub-session", active: true, items: [], pending: [], paused: false,
                               mode: .oneAtATime, background: background), for: pi.agent.id)
        return (pi, try ScratchServer(dir: h.dir))
    }

    private func resume(_ original: PiAgent, on host: ScratchServer, env: [String: String] = [:]) async throws -> PiAgent {
        let log = host.dir.appendingPathComponent("resumed-\(UUID().uuidString).log")
        let session = try await host.server.createSession(params: CreateSessionParams(
            cwd: host.dir.path, command: StubPi.command,
            env: env.merging(["STUB_PI_LOG": log.path, "SHEPHERD_AGENT_ID": original.agent.id.rawValue]) { $1 }, runtime: .rpc),
            resuming: "stub-session")
        var tab = try #require(host.server.state.tabs.first { $0.id == original.agent.tabID })
        tab.layout = tab.layout.updatingLeaf(try #require(original.agent.paneID)) { $0.sessionID = session.id }
        try await host.server.updateTab(tab)
        return PiAgent(host: host, agent: original.agent, sessionID: session.id, log: log)
    }

    /// The pi Retry starts: bound to the pane by `updatePaneSession`, as the app does.
    private func resumeAfterRetry(_ original: PiAgent, on host: ScratchServer) async throws -> PiAgent {
        let log = host.dir.appendingPathComponent("retried-\(UUID().uuidString).log")
        let session = try await host.server.createSession(params: CreateSessionParams(
            cwd: host.dir.path, command: StubPi.command,
            env: ["STUB_PI_LOG": log.path, "SHEPHERD_AGENT_ID": original.agent.id.rawValue], runtime: .rpc), resuming: "stub-session")
        try await host.server.updatePaneSession(tabID: original.agent.tabID, paneID: try #require(original.agent.paneID), sessionID: session.id)
        return PiAgent(host: host, agent: original.agent, sessionID: session.id, log: log)
    }

    @Test(arguments: ["stop", "head", "checks", "closed"])
    func onlyTheDeskMayRecoverAssignedWorkers(_ change: String) async throws {
        let (pi, host) = try await restartedMidTurn()
        defer { host.stop() }
        let server = host.server, id = pi.agent.id
        // Stub Pi doesn't publish its session through the status extension.
        try await server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == id }) else { throw SessionServerError.noSuchAgent(id) }
            state.agents[index].piSessionID = "stub-session"
        }
        let reader = try #require(server.state.agents.first { $0.id == id })
        #expect(await server.agentsNeedingStartupRecovery().contains(reader.id))
        let (owner, target) = try await Fixture.interruptedReviewer(reader, on: server)
        try await Fixture.changeReview(change, owner: owner, target: target, on: server)
        #expect(await server.agentsNeedingStartupRecovery().isEmpty)
        let restored = try await resume(pi, on: host)
        let ready = try await restored.ready()
        try await eventually("legacy checkpoint retired without engine resume") {
            try await server.enqueue { server.handOffCheckpoint(for: reader.id) == nil }
        }
        #expect(restored.stdin("get_restart_recovery").isEmpty && restored.stdin("resume_session").isEmpty)
        #expect(restored.stdin("prompt").isEmpty)
        #expect(try await restored.send("explicit input", from: ready).failureCode == nil)
        #expect(try await restored.waitForStdin("prompt")["message"] as? String == "explicit input")
    }

    private func assignedWorker(_ host: ScratchServer) async throws -> PiAgent {
        let pi = try await PiAgent.launch(on: host)
        _ = try await pi.ready()
        try await pi.bindPane()
        let id = pi.agent.id
        try await host.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == id }) else { throw SessionServerError.noSuchAgent(id) }
            state.agents[index].piSessionID = "stub-session"
        }
        return pi
    }

    @Test(arguments: ["checks", "stop", "head", "paused"])
    func workerQueueKeepsItsIntentAcrossEngineRestart(_ change: String) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await assignedWorker(h)
        let reader = try #require(h.server.state.agents.first { $0.id == pi.agent.id })
        let (owner, target) = try await Fixture.interruptedReviewer(reader, on: h.server)
        _ = try await pi.send("slow", from: try await pi.ready())
        let running = try await pi.snapshot { $0.running && !$0.provisional.isEmpty }
        let image = NativeImage(mimeType: "image/png", data: Data([137, 80, 78, 71]))
        _ = try await pi.send("my follow-up", images: [image], from: running)
        if change == "paused" {
            _ = try await pi.request(.abort(expectedSessionID: running.piSessionID, generation: running.generation, operationID: UUID()))
            _ = try await pi.snapshot { !$0.running && $0.queue?.paused == true }
        } else {
            try await Fixture.changeReview(change, owner: owner, target: target, on: h.server)
        }
        let directory = try crashCopy(of: h)
        h.stop(keepFiles: true)
        let next = try ScratchServer(dir: directory)
        defer { next.stop() }
        let current = change == "checks"
        #expect(await next.server.agentsNeedingStartupRecovery().contains(reader.id) == current)
        let restored = try await resume(pi, on: next)
        let snapshot = try await restored.ready()
        if current {
            let prompt = try await restored.waitForStdin("prompt")
            #expect(prompt["message"] as? String == "my follow-up")
            #expect((prompt["images"] as? [[String: Any]])?.first?["data"] as? String == image.data.base64EncodedString())
            #expect(restored.stdin("prompt").count == 1)
        } else {
            #expect(snapshot.queue?.paused == true && snapshot.queue?.items.first?.text == "my follow-up")
            #expect(restored.stdin("prompt").isEmpty)
        }
        #expect(restored.stdin("resume_session").isEmpty)
    }

    @Test(arguments: ["stop", "head", "checks"])
    func workerAdmissionAndSecondCrash(_ change: String) async throws {
        let first = try ScratchServer.fresh()
        defer { first.stop() }
        let original = try await assignedWorker(first)
        let id = original.agent.id
        let reader = try #require(first.server.state.agents.first { $0.id == id })
        let (owner, target) = try await Fixture.interruptedReviewer(reader, on: first.server)
        try await first.server.commitStateOffQueue { state in
            guard let i = state.agents.firstIndex(where: { $0.id == owner }) else { throw SessionServerError.noSuchAgent(owner) }
            state.agents[i].orchestrator?.work[1].continuation = nil
        }
        _ = try await original.send("slow", from: try await original.ready())
        _ = try await original.snapshot { $0.running && !$0.provisional.isEmpty }
        let h = try ScratchServer(dir: crashCopy(of: first))
        defer { h.stop() }
        first.stop(keepFiles: true)
        let server = h.server
        let pi = try await resume(original, on: h, env: ["STUB_PI_PROMPT_GATE": h.dir.appendingPathComponent("release").path])
        _ = try await pi.ready()
        #expect(pi.stdin("resume_session").isEmpty && pi.stdin("prompt").isEmpty)
        let operation = UUID()
        try await server.commitStateOffQueue { state in
            guard let i = state.agents.firstIndex(where: { $0.id == owner }) else { throw SessionServerError.noSuchAgent(owner) }
            state.agents[i].orchestrator?.work[1].continuation = .init(operation: operation, conversation: "stub-session")
        }
        let item = try #require(server.state.agents.first { $0.id == owner }?.orchestrator?[2])
        var attempt = try #require(InterruptedWork(leadID: owner, item: item, state: server.state))
        attempt.generation = try await pi.thread { $0.generation }
        let wake = try #require(OrchestratorWake.continuation(attempt))
        let client = try ExtensionClient(path: h.socketPath)
        defer { client.closeConnection() }
        try client.send(.helloAgent(agentID: id))
        try client.send(.listPanes(id: 1, agentID: id))
        _ = try client.readReply()
        let push = Task { await server.pushMessage(toAgent: id, text: "slow", wake: wake) }
        guard case .message(let delivery, _, _) = try client.readReply() else {
            Issue.record("Missing worker offer"); return
        }
        try client.send(.peerMessageReceived(agentID: id, deliveryID: delivery, continuationGate: true))
        let prompt = try await pi.waitForStdin("prompt")
        #expect(prompt["message"] as? String == "\u{2063}shepherd-continuation:\(delivery)\nslow")
        let pending = try #require(try store(h).checkpoint(for: id)?.pending.first)
        #expect(pending.continuation == item.continuation && pending.entry.id == wake.operation)
        try await Fixture.changeReview(change, owner: owner, target: target, on: server)
        try client.send(.admitContinuation(id: 2, agentID: id, deliveryID: delivery))
        let answer = try client.readReply()
        if change == "checks" {
            #expect(answer == .ok(id: 2))
            try client.send(.admitContinuation(id: 3, agentID: id, deliveryID: delivery))
            guard case .error = try client.readReply() else { Issue.record("Gate reused"); return }
            try Data().write(to: h.dir.appendingPathComponent("release"))
            #expect(await push.value)
            _ = try await pi.snapshot { $0.running && !$0.provisional.isEmpty }
            try await eventually("accepted worker turn checkpointed") {
                let saved = try store(h).checkpoint(for: id)
                return saved?.active == true && saved?.pending.isEmpty == true
            }
            try await eventually("durable receipt for interrupted second turn") {
                server.originStore.loadSession(sessionID: "stub-session").entries.contains { $0.record.operationID == operation }
            }
        } else {
            guard case .error = answer else { Issue.record("Stale worker admitted"); return }
        }
        let directory = try crashCopy(of: h)
        if change == "checks" {
            try FileManager.default.copyItem(at: h.dir.appendingPathComponent("thread-origins"),
                                             to: directory.appendingPathComponent("thread-origins"))
        }
        h.stop(keepFiles: true)
        _ = await push.value
        let next = try ScratchServer(dir: directory)
        defer { next.stop() }
        #expect(await next.server.agentsNeedingStartupRecovery().isEmpty)
        let restored = try await resume(pi, on: next)
        let ready = try await restored.ready()
        #expect(ready.queue?.items.isEmpty != false && !ready.running)
        if change == "checks" {
            #expect(try await restored.thread { wake.survived(in: $0) })
            // Keep the lead offline: this fixture only launches the scratch worker.
            try await next.server.commitStateOffQueue { state in
                guard let i = state.agents.firstIndex(where: { $0.id == owner }) else { throw SessionServerError.noSuchAgent(owner) }
                state.agents[i].status = .blocked
            }
            await checkUncertainWorker(on: next.server)
            #expect(next.server.state.agents.first { $0.id == owner }?.orchestrator?[2]?.state == .needsYou)
        }
        #expect(restored.stdin("resume_session").isEmpty && restored.stdin("prompt").isEmpty)
        _ = try await restored.send("personal", from: ready)
        _ = try await restored.snapshot { !$0.running && $0.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text == "personal" } } }
        #expect(restored.stdin("prompt").compactMap { $0["message"] as? String } == ["personal"])
    }

    @MainActor private func checkUncertainWorker(on server: SessionServer) async {
        let hosting = ThreadHosting(defaults: {
            .init(model: "stub/model-a", thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        server.serveOrchestrators(hosting)
        await server.orchestratorDesk?.continueInterrupted(after: 0)
        server.orchestratorDesk = nil
    }

    @Test func recoveryBootstrapFinishesWhenOwnershipIsBoundAfterPiAlreadyServes() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let log = h.dir.appendingPathComponent("late-bound-stdin.log")
        // PiAgent.launch can reach this order naturally under load. Gate on the actual RPC
        // bootstrap before publishing any Agent/Tab; do not synthesize recovery readiness.
        let session = try await h.server.createSession(params: CreateSessionParams(
            cwd: h.dir.path, command: StubPi.command, env: ["STUB_PI_LOG": log.path], runtime: .rpc))
        try await eventually("unbound pi completed RPC bootstrap") { await h.server.threadServes(sessionID: session.id) }
        let space = Space(name: "late-bound", path: h.dir.path)
        try await h.server.addSpace(space)
        let pane = LeafPane(sessionID: session.id, cwd: h.dir.path)
        let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
        let agent = Agent(name: "late-bound", spaceID: space.id, tabID: tab.id, paneID: pane.id)
        try await h.server.addAgent(agent, withTab: tab)
        try await h.server.enqueue {
            let thread = try #require(h.server.rpcThread(forAgent: agent.id))
            #expect(thread.isServable && !thread.historyUnread)
            try #require(!thread.restoringRecovery, "late binding must finish the real recovery lifecycle")
        }
        let pi = PiAgent(host: h, agent: agent, sessionID: session.id, log: log)
        #expect(try await pi.send("tools:0 after late binding", from: try await pi.ready()).failureCode == nil)
        _ = try await pi.snapshot("late-bound ordinary input settled") { !$0.running && $0.messages.contains { $0.role == "user" && $0.blocks.contains { $0.text == "tools:0 after late binding" } } }
        #expect(pi.stdin("prompt").count == 1)
    }

    @Test(arguments: [false, true])
    func workingAgentsAndTheirQueueSurviveAnAppRestart(remoteUpdate: Bool) async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        let idle = try await pi.ready()
        _ = try await pi.send("slow", from: idle)
        let working = try await pi.snapshot { $0.running && !$0.provisional.isEmpty }
        let image = NativeImage(mimeType: "image/png", data: Data([137, 80, 78, 71]))
        _ = try await pi.send("queued work", images: [image], from: working)
        let saved = try #require(try store(h).checkpoint(for: pi.agent.id))
        #expect(saved.active && saved.items.first?.entry.text == "queued work")
        #expect(await h.server.agentsNeedingStartupRecovery() == [pi.agent.id])
        #expect(try store(h).checkpoint(for: pi.agent.id) == saved, "Admission does not consume a recovery attempt")
        #expect(saved.items.first?.images == [image])
        if remoteUpdate {
            #expect(await h.server.hostUpdateBlockReason() == nil)
            #expect(await h.server.reserveHostUpdate())
            #expect(await h.server.hostUpdateCanRestart())
            let canTerminate = await withCheckedContinuation { continuation in
                h.server.checkHostUpdateTermination { continuation.resume(returning: $0) }
            }
            #expect(canTerminate)
        }
        h.stop(keepFiles: true)
        #expect(try store(h).checkpoint(for: pi.agent.id) == saved, "Shutdown must not replace active intent with idle")

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let continuation = try await restored.waitForStdin("resume_session")
        #expect(continuation["message"] == nil)
        let queued = try await restored.waitForStdin("prompt")
        #expect(queued["message"] as? String == "queued work")
        let images = try #require(queued["images"] as? [[String: Any]])
        #expect(images.first?["data"] as? String == image.data.base64EncodedString())
        _ = try await restored.snapshot { !$0.running && $0.queue?.items.isEmpty != false && !$0.provisional.contains { $0.entryID.hasPrefix("pending:") } }
        try await eventually("the settled checkpoint to clear") { try store(restarted).checkpoint(for: pi.agent.id) == nil }
    }

    /// A turn held for an update hears nothing from pi until the host stops it, which is no stall. The stall watch used to stop a
    /// turn parked past its bound ("No response from the model in 10 minutes"), and a failed turn is not resumed, so after
    /// the update the thread sat with nothing running until someone typed. Held past the bound, it now resumes on the next build.
    @Test func aTurnParkedForAnUpdatePastTheStallBoundResumesAfterTheRestart() async throws {
        let h = try ScratchServer.fresh()
        h.server.threadStallBound = .seconds(1)
        let pi = try await PiAgent.launch(on: h)
        let idle = try await pi.ready()
        let status = try ExtensionClient(path: h.socketPath)
        defer { status.closeConnection() }
        try status.send(.setAgentStatus(agentID: pi.agent.id, status: .working))
        try await eventually("the agent to read working") { h.server.state.agents.first { $0.id == pi.agent.id }?.status == .working }
        let exited = Locked(false)
        let drain = await HostDrain(server: h.server, poll: .milliseconds(10)) { exited.withValue { $0 = true } }
        await drain.begin("bundle version 1002 is now 1008")
        #expect(try status.readReply() == .drainingForUpdate)
        // "stall": the request goes out and nothing comes back, as a pi holding at its park looks to the host.
        _ = try await pi.send("stall", from: idle)
        let piSessionID = try #require(try await pi.snapshot { $0.running && !$0.provisional.isEmpty }.piSessionID)
        try status.send(.parkForUpdate(id: 1, agentID: pi.agent.id, piSessionID: piSessionID))
        try await eventually("the parked host to exit") { exited.current }

        try await eventually("the stall bound to pass three times over while parked") {
            try await pi.thread { $0.lastEventAt.duration(to: .now) > .seconds(3) }
        }
        let parked = try await pi.snapshot()
        #expect(parked.running && parked.parkedForUpdate == true && parked.messages.last?.status != "error")
        #expect(pi.stdin("abort").isEmpty, "the stall watch leaves a parked turn alone")
        let saved = try #require(try store(h).checkpoint(for: pi.agent.id))
        #expect(saved.active && saved.operationID == nil)
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        #expect(await restarted.server.agentsNeedingStartupRecovery() == [pi.agent.id])
        let restored = try await resume(pi, on: restarted)
        let continuation = try await restored.waitForStdin("resume_session")
        #expect(continuation["message"] == nil, "nothing is said to the model")
        _ = try await restored.snapshot("the resumed turn to finish") { !$0.running && $0.messages.last?.role == "assistant" }
    }

    @Test func explicitStopKeepsQueuedWorkPausedAfterRestart() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("slow", from: try await pi.ready())
        let working = try await pi.snapshot { $0.running }
        _ = try await pi.send("stay queued", from: working)
        _ = try await pi.request(.abort(expectedSessionID: working.piSessionID, generation: working.generation, operationID: UUID()))
        let paused = try await pi.snapshot { !$0.running && $0.queue?.paused == true }
        #expect(paused.queue?.items.first?.text == "stay queued")
        #expect(await h.server.agentsNeedingStartupRecovery().isEmpty)
        h.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let ready = try await restored.ready()
        #expect(ready.queue?.paused == true && ready.queue?.items.first?.text == "stay queued")
        #expect(restored.stdin("prompt").isEmpty)
    }

    /// Send now on a turn pi never stops (held in a hook that doesn't hear the abort), then a restart: the message is what the
    /// person asked to go next, so the next build sends it. It used to come back in a paused queue with no notice, because the
    /// checkpoint read the interrupt's stop as Stop.
    @Test func aSendNowWhoseStopNeverLandedIsDeliveredAfterRestart() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("stall", from: try await pi.ready())
        let running = try await pi.snapshot { $0.running && !$0.provisional.isEmpty }
        try Data().write(to: h.dir.appendingPathComponent("ignore-abort"))
        let now = UUID()
        #expect(try await pi.send("tools:0 do this instead", delivery: .interrupt, operationID: now, from: running) == .accepted(operationID: now))
        _ = try await pi.waitForStdin("abort")
        try await eventually("the interrupt's message to be saved for recovery") {
            try self.store(h).checkpoint(for: pi.agent.id)?.items.contains { $0.entry.id == now } == true
        }
        let saved = try #require(try store(h).checkpoint(for: pi.agent.id))
        #expect(!saved.paused, "an interrupt is not Stop: its message is meant to go")
        #expect(await h.server.agentsNeedingStartupRecovery() == [pi.agent.id])
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let sent = try await restored.waitForStdin("prompt")
        #expect(sent["message"] as? String == "tools:0 do this instead")
        #expect(restored.stdin("resume_session").isEmpty, "the turn it replaced is not continued")
        _ = try await restored.snapshot("the message's turn to finish") { !$0.running && $0.queue?.items.isEmpty != false }
    }

    @Test(arguments: ["idle", "settled", "question", "stopped"])
    func idleWaitingSettledAndStoppedAgentsDoNotContinue(mode: String) async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        let idle = try await pi.ready()
        if mode == "question" {
            _ = try await pi.send("question", from: idle)
            _ = try await pi.snapshot { !$0.dialogs.isEmpty }
        } else if mode != "idle" {
            _ = try await pi.send(mode == "stopped" ? "slow" : "hello", from: idle)
            if mode == "stopped" {
                let working = try await pi.snapshot { $0.running }
                _ = try await pi.request(.abort(expectedSessionID: working.piSessionID, generation: working.generation, operationID: UUID()))
            }
            _ = try await pi.snapshot { !$0.running && !$0.provisional.contains { $0.entryID.hasPrefix("pending:") } }
        }
        #expect(try store(h).checkpoint(for: pi.agent.id) == nil)
        #expect(await h.server.agentsNeedingStartupRecovery().isEmpty)
        h.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        _ = try await restored.ready()
        #expect(restored.stdin("prompt").isEmpty)
    }

    @Test(arguments: [AgentRecoveryStore.attemptLimit - 1, AgentRecoveryStore.attemptLimit], [false, true])
    func recoveryAttemptsAreDurablyBoundedEvenWithAPausedQueue(previousAttempts: Int, paused: Bool) async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.ready()
        // This fixture binds after pi bootstraps; record the session as the production
        // extension does before testing startup's conversation-identity check.
        var agent = try #require(h.server.state.agents.first { $0.id == pi.agent.id })
        agent.piSessionID = "stub-session"
        try await h.server.updateAgent(agent)
        h.stop(keepFiles: true)
        try store(h).save(.init(sessionID: "stub-session", active: true, items: [], pending: [], paused: paused,
                               mode: .oneAtATime, attempts: previousAttempts), for: pi.agent.id)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let admitted = await restarted.server.agentsNeedingStartupRecovery()
        #expect(admitted == (previousAttempts < AgentRecoveryStore.attemptLimit ? [pi.agent.id] : []),
                "A paused queue does not cancel its active turn's authorized recovery")
        let restored = try await resume(pi, on: restarted)
        _ = try await restored.ready()
        if previousAttempts < AgentRecoveryStore.attemptLimit {
            _ = try await restored.waitForStdin("resume_session")
            #expect(restored.stdin("prompt").isEmpty)
        } else {
            #expect(restored.stdin("prompt").isEmpty && restored.stdin("resume_session").isEmpty, "No fourth automatic continuation")
        }
    }

    @Test func anUncleanCheckpointRecoversASendNotYetConsumedByPi() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("tools:0 hold-start", from: try await pi.ready())
        _ = try await pi.snapshot { $0.running && $0.provisional.contains { $0.entryID.hasPrefix("pending:") } }
        let checkpoint = try #require(try store(h).checkpoint(for: pi.agent.id))
        #expect(checkpoint.pending.first?.entry.text == "tools:0 hold-start")
        let crashDirectory = try crashCopy(of: h)
        h.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: crashDirectory)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let paused = try await restored.snapshot { $0.queue?.paused == true }
        #expect(paused.queue?.items.first?.text == "tools:0 hold-start")
        #expect(restored.stdin("prompt").isEmpty)
        #expect(restored.stdin("resume_session").isEmpty, "Unknown input delivery must not cause a continuation")
    }

    /// A send pi never started comes back as it was sent: its words without the fence, its element, and on its own.
    @Test func aRecoveredSendKeepsItsElementAndStillGoesAlone() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        let element = BrowserElement(page: "http://localhost:5173/checkout", selector: "button.pay", label: "Pay", width: 240, height: 44,
                                     html: "<button>Pay</button>")
        let ready = try await pi.ready()
        _ = try await pi.request(.send(expectedSessionID: ready.piSessionID, generation: ready.generation, operationID: UUID(),
                                       text: "tools:0 hold-start", delivery: .followUp, browserElements: [element]))
        let starting = try await pi.snapshot { $0.running && $0.provisional.contains { $0.entryID.hasPrefix("pending:") } }
        _ = try await pi.send("then the docs", from: starting)
        _ = try await pi.snapshot { $0.queue?.items.count == 1 }
        let checkpoint = try #require(try store(h).checkpoint(for: pi.agent.id))
        let saved = try #require(checkpoint.pending.first)
        #expect(saved.entry.text == "tools:0 hold-start" && saved.entry.elements == [element.withoutHTML])
        #expect(saved.goesAlone && saved.context != nil)
        let crashDirectory = try crashCopy(of: h)
        h.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: crashDirectory)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let paused = try await restored.snapshot { $0.queue?.paused == true && $0.queue?.items.count == 2 }
        let rows = try #require(paused.queue?.items)
        #expect(rows.map(\.text) == ["tools:0 hold-start", "then the docs"])
        #expect(rows.first?.elements == [element.withoutHTML])

        _ = try await restored.queue(.setMode(mode: .all), from: paused)
        _ = try await restored.queue(.sendNow(ids: rows.map(\.id)), from: paused)
        FileManager.default.createFile(atPath: crashDirectory.appendingPathComponent("start").path, contents: nil)
        let first = try #require(try await restored.waitForStdin("prompt")["message"] as? String)
        let parsed = try #require(BrowserElementFence.parse(first))
        #expect(parsed.elements == [element] && parsed.text == "tools:0 hold-start")
        let second = try await restored.waitForStdin("prompt", count: 2)
        #expect(second["message"] as? String == "then the docs")
    }

    @Test func heldQueueEditsWaitWhileTheInterruptedTurnRecovers() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("slow", from: try await pi.ready())
        let working = try await pi.snapshot { $0.running }
        _ = try await pi.send("being edited", from: working)
        let queued = try await pi.snapshot { $0.queue?.items.count == 1 }
        _ = try await pi.queue(.hold(id: try #require(queued.queue?.items.first?.id), held: true), from: queued)
        h.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        _ = try await restored.waitForStdin("resume_session")
        let settled = try await restored.snapshot { !$0.running && $0.queue?.paused == true }
        #expect(settled.queue?.items.first?.text == "being edited")
        #expect(restored.stdin("prompt").isEmpty, "Recover the turn without injecting input or sending the unfinished queue edit")
    }

    @Test(arguments: ["automation", "goal"])
    func featureOwnedWorkDoesNotCreateOrdinaryRecovery(kind: String) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        h.server.setGoalsEnabled(true)
        let goalFile = h.dir.appendingPathComponent("goal.json")
        let goal = NativeGoal(id: GoalProjectionTests.id, text: "finish", state: .working, tokensUsed: 0)
        try JSONEncoder().encode(goal).write(to: goalFile)
        let env = kind == "goal" ? ["STUB_PI_GOAL_FILE": goalFile.path, "SHEPHERD_EXT_GOAL": "1", "SHEPHERD_GOALS_ENABLED": "1"] : [:]
        let pi = try await PiAgent.launch(on: h, env: env)
        if kind == "automation" {
            try await h.server.addAutomation(Automation(name: "watch", prompt: "work", cwd: h.dir.path, agentID: pi.agent.id))
        } else {
            _ = try await pi.snapshot { $0.goal == goal }
        }
        _ = try await pi.send("slow", from: try await pi.ready())
        _ = try await pi.snapshot { $0.running }
        #expect(try store(h).checkpoint(for: pi.agent.id) == nil)
    }

    @Test func anOpeningPromptIsCheckpointedBeforeBootstrapAndSentOnlyOnce() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_STARTUP_GATE": "boot"])
        let opening = try #require(OpeningPrompt("hello", agentID: pi.agent.id))
        await h.server.sendOpeningPrompt(opening, sessionID: pi.sessionID)
        #expect(try store(h).checkpoint(for: pi.agent.id)?.pending.first?.entry.text == "hello")
        FileManager.default.createFile(atPath: h.dir.appendingPathComponent("boot").path, contents: nil)
        _ = try await pi.snapshot { !$0.running && $0.messages.count == 5 }
        #expect(pi.stdin("prompt").count == 1, "The current opening prompt is not an old recovery checkpoint")
    }

    @Test func failedStartsDoNotConsumeRecoveryOrOverwriteItsCheckpoint() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("slow", from: try await pi.ready())
        _ = try await pi.snapshot { $0.running }
        h.stop(keepFiles: true)
        let saved = try #require(try store(h).checkpoint(for: pi.agent.id))
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_STARTUP_EXIT": "1"])
        try await eventually("the failed start") { await restarted.server.sessionInfo(sessionID: restored.sessionID)?.isAlive == false }
        #expect(try store(restarted).checkpoint(for: pi.agent.id) == saved)
        #expect(restored.stdin("prompt").isEmpty)
    }

    @Test func persistenceFailureRejectsANewSendInsteadOfLosingIt() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        let idle = try await pi.ready()
        // A file where the checkpoint directory must be makes atomic persistence impossible.
        try Data().write(to: h.dir.appendingPathComponent("agent-recovery"))
        #expect(try await pi.send("do not lose this", from: idle).failureCode == "persist_failed")
        #expect(pi.stdin("prompt").isEmpty)
    }

    @Test(arguments: [false, true])
    func uncertainInputsAreReconciledRatherThanBlindlyReplayed(expanded: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.ready()
        h.stop(keepFiles: true)
        let text = expanded ? "/skill deployment" : "user text"
        let historyText = expanded ? "Expanded skill instructions for deployment" : text
        let history: [[String: Any]] = [["role": "user", "timestamp": 1000,
                                       "content": [["type": "text", "text": historyText]]]]
        let messages = h.dir.appendingPathComponent("messages.json")
        try JSONSerialization.data(withJSONObject: history).write(to: messages)
        let input = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: UUID(), text: text, sentAt: 1000), images: [])
        try store(h).save(.init(sessionID: "stub-session", active: false, items: [], pending: [input], paused: false,
                               mode: .oneAtATime), for: pi.agent.id)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_MESSAGES_FILE": messages.path])
        let paused = try await restored.snapshot { $0.queue?.paused == true }
        #expect(paused.queue?.items.first?.text == text, "Uncertain user input remains unchanged, never wrapped in host instructions")
        #expect(restored.stdin("prompt").isEmpty && restored.stdin("resume_session").isEmpty)
    }

    @Test func repeatedCrashesDuringRecoveryHitTheDurableAttemptBound() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("slow", from: try await pi.ready())
        _ = try await pi.snapshot { $0.running }
        h.stop(keepFiles: true)
        for attempt in 1...(AgentRecoveryStore.attemptLimit + 1) {
            let restarted = try ScratchServer(dir: h.dir)
            let restored = try await resume(pi, on: restarted,
                                            env: ["STUB_PI_RESUME_GATE": h.dir.appendingPathComponent("never").path])
            _ = try await restored.ready()
            if attempt <= AgentRecoveryStore.attemptLimit {
                _ = try await restored.waitForStdin("resume_session")
                let checkpoint = try #require(try store(restarted).checkpoint(for: pi.agent.id))
                #expect(checkpoint.attempts == attempt)
                #expect(checkpoint.active && checkpoint.pending.isEmpty, "Host recovery instructions must not become queued user inputs")
            } else {
                #expect(restored.stdin("prompt").isEmpty && restored.stdin("resume_session").isEmpty, "Repeated crashes cannot cause an unlimited recovery loop")
            }
            restarted.stop(keepFiles: true)
        }
    }

    @Test(arguments: [false, true])
    func restartReservationPrecedesPreparationAndStopCanCancelIt(stop: Bool) async throws {
        let (pi, restarted) = try await restartedMidTurn()
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_STARTUP_GATE": "restart-boot"])
        let gate = RestartPreparationGate()
        try await restarted.server.enqueue {
            restarted.server.rpcThread(forAgent: pi.agent.id)?.beforePrompt = { gate.pending = $0 }
        }
        FileManager.default.createFile(atPath: restarted.dir.appendingPathComponent("restart-boot").path, contents: nil)
        try await eventually("restart preparation") { try await restarted.server.enqueue { gate.pending != nil } }
        let saved = try #require(try store(restarted).checkpoint(for: pi.agent.id))
        #expect(saved.operationID != nil && saved.token != nil && saved.fence != nil && saved.active)
        #expect(restored.stdin("resume_session").isEmpty && restored.stdin("prompt").isEmpty)
        if stop {
            let ready = try await restored.ready()
            #expect(try await restored.request(.abort(expectedSessionID: ready.piSessionID, generation: ready.generation,
                                                     operationID: UUID())).failureCode == nil)
        }
        try await restarted.server.enqueue { gate.pending?(); gate.pending = nil }
        if stop {
            #expect(restored.stdin("resume_session").isEmpty)
        } else {
            let sent = try await restored.waitForStdin("resume_session")
            #expect((sent["operationID"] as? String)?.lowercased() == saved.operationID?.uuidString.lowercased())
            #expect(sent["token"] as? String == saved.token)
        }
        #expect(restored.stdin("prompt").isEmpty)
    }

    @Test func aRefusedContinuationWithNothingQueuedSaysSoInTheThread() async throws {
        let (pi, restarted) = try await restartedMidTurn()
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_RESTART_REFUSAL": "recovery_unsupported"])
        _ = try await restored.snapshot("the reason in the thread") { s in
            (s.messages + s.provisional).contains { $0.blocks.first?.text.contains("no safe engine continuation") == true }
        }
        #expect(restored.stdin("resume_session").isEmpty && restored.stdin("prompt").isEmpty)
    }

    /// A turn whose reply was over, waiting on background work, is not an interrupted turn: the restart ended the work,
    /// and the thread says which.
    @Test func aRestartDuringABackgroundWaitNamesTheWorkAndContinuesNothing() async throws {
        let (pi, restarted) = try await restartedMidTurn(background: "slow build")
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let s = try await restored.snapshot("the work the restart ended") { s in
            (s.messages + s.provisional).contains { $0.blocks.first?.text.contains("slow build") == true }
        }
        let row = try #require((s.messages + s.provisional).first { $0.blocks.first?.text.contains("slow build") == true })
        #expect(row.role == "custom" && row.blocks.first?.text == "The restart ended background work that hadn't finished: slow build")
        #expect(restored.stdin("resume_session").isEmpty && restored.stdin("get_restart_recovery").isEmpty && restored.stdin("prompt").isEmpty)
        // The next restart has no work to name; the line stays in the thread's record.
        restarted.stop(keepFiles: true)
        let again = try ScratchServer(dir: restarted.dir)
        defer { again.stop() }
        let reopened = try await resume(pi, on: again)
        _ = try await reopened.snapshot("the line after a second restart") { s in
            (s.messages + s.provisional).contains { $0.blocks.first?.text == row.blocks.first?.text }
        }
    }

    @Test func theCheckpointSaysATurnOnlyWaitsForBackgroundWork() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("slow", from: try await pi.ready())
        _ = try await pi.snapshot { $0.running && !$0.provisional.isEmpty }
        try await pi.thread { $0.handle(.backgroundWait(on: "slow build")) }
        try await eventually("the wait is saved") { try store(h).checkpoint(for: pi.agent.id)?.background == "slow build" }
        try await pi.thread { $0.handle(.backgroundWait(on: nil)) }
        try await eventually("the turn goes on") { try store(h).checkpoint(for: pi.agent.id)?.background == nil }
    }

    @Test(arguments: ["unknown", "settled", "absent", "absent-new-runtime", "changed-fence", "legacy"])
    func restartOperationsReconcileBeforeAnyNewModelCall(outcome: String) async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.ready()
        h.stop(keepFiles: true)
        let id = UUID()
        let queued = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: UUID(), text: "actual queued input", sentAt: 1000), images: [])
        try store(h).save(.init(sessionID: "stub-session", active: true, items: [queued], pending: [], paused: false,
                               mode: .oneAtATime, attempts: 1, operationID: id, token: String(repeating: "a", count: 64),
                               fence: outcome == "legacy" ? nil : String(repeating: "b", count: 64)), for: pi.agent.id)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        var env: [String: String] = [:]
        if ["unknown", "settled"].contains(outcome) { env["STUB_PI_RESTART_RECEIPT_STATE"] = outcome }
        if outcome == "absent-new-runtime" { env["STUB_PI_RESTART_TOKEN"] = String(repeating: "c", count: 64) }
        if outcome == "changed-fence" { env["STUB_PI_RESTART_FENCE"] = String(repeating: "d", count: 64) }
        let restored = try await resume(pi, on: restarted, env: env)
        _ = try await restored.waitForStdin("get_recovery_operation")
        if ["unknown", "changed-fence", "legacy"].contains(outcome) {
            _ = try await restored.snapshot { $0.queue?.paused == true }
            #expect(restored.stdin("resume_session").isEmpty && restored.stdin("prompt").isEmpty)
        } else {
            if outcome.hasPrefix("absent") {
                let operation = try await restored.waitForStdin("resume_session")
                #expect((operation["operationID"] as? String)?.lowercased() == id.uuidString.lowercased())
                #expect(operation["token"] as? String == String(repeating: outcome == "absent-new-runtime" ? "c" : "a", count: 64))
            }
            #expect(try await restored.waitForStdin("prompt")["message"] as? String == "actual queued input")
            if outcome == "settled" { #expect(restored.stdin("resume_session").isEmpty) }
        }
    }

    @Test(arguments: [false, true])
    func stopOrNewInputFencesADelayedEngineRecoveryCheck(stop: Bool) async throws {
        let (pi, restarted) = try await restartedMidTurn()
        defer { restarted.stop() }
        let gate = restarted.dir.appendingPathComponent("release-recovery")
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_RESTART_CHECK_GATE": gate.path])
        _ = try await restored.waitForStdin("get_restart_recovery")
        let ready = try await restored.ready()
        if stop {
            #expect(try await restored.request(.abort(expectedSessionID: ready.piSessionID, generation: ready.generation,
                                                     operationID: UUID())).failureCode == nil)
        } else {
            #expect(try await restored.send("new actual input", from: ready).failureCode == nil)
            #expect(try await restored.waitForStdin("prompt")["message"] as? String == "new actual input")
        }
        FileManager.default.createFile(atPath: gate.path, contents: nil)
        _ = try await restored.snapshot { !$0.running }
        #expect(restored.stdin("resume_session").isEmpty, "Late recovery preflight cannot override newer user intent")
    }

    @Test(arguments: ["recovery_uncertain_tool", "recovery_completed"])
    func engineCheckpointsKeepUnsafeWorkPausedAndDrainAfterDurableCompletion(reason: String) async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.ready()
        h.stop(keepFiles: true)
        let queued = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: UUID(), text: "keep queued", sentAt: 1000), images: [])
        try store(h).save(.init(sessionID: "stub-session", active: true, items: [queued], pending: [], paused: false,
                               mode: .oneAtATime), for: pi.agent.id)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_RESTART_REFUSAL": reason])
        if reason == "recovery_completed" {
            #expect(try await restored.waitForStdin("prompt")["message"] as? String == "keep queued")
        } else {
            let paused = try await restored.snapshot { $0.queue?.paused == true }
            #expect(paused.queue?.items.first?.text == "keep queued")
            #expect(restored.stdin("prompt").isEmpty)
        }
        #expect(restored.stdin("resume_session").isEmpty)
    }

    @Test func stopSurvivesALateAgentStartAndAnUncleanRestart() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("late-start", from: try await pi.ready())
        _ = try await pi.waitForStdin("prompt")
        FileManager.default.createFile(atPath: h.dir.appendingPathComponent("clear-gate").path, contents: nil)
        let snapshot = try await pi.snapshot()
        let stopping = Task { try await pi.request(.abort(expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: UUID())) }
        _ = try await pi.waitForStdin("clear_queue")
        #expect(try store(h).checkpoint(for: pi.agent.id)?.active != true)
        FileManager.default.createFile(atPath: h.dir.appendingPathComponent("late-start").path, contents: nil)
        _ = try await pi.snapshot {
            $0.running && $0.provisional.contains {
                $0.role == "user" && !$0.entryID.hasPrefix("pending:") && $0.blocks.first?.text == "late-start"
            }
        }
        #expect(try store(h).checkpoint(for: pi.agent.id)?.active != true, "A late agent_start cannot undo Stop")
        let crashDirectory = try crashCopy(of: h)
        h.stop(keepFiles: true)
        _ = try? await stopping.value
        let restarted = try ScratchServer(dir: crashDirectory)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        _ = try await restored.ready()
        #expect(restored.stdin("prompt").isEmpty)
    }

    @Test(arguments: [false, true])
    func degradedHistoryPreservesDeferredRecoveryUntilReconciliation(savedRecovery: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.ready()
        h.stop(keepFiles: true)
        let queued = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: UUID(), text: "old saved work", sentAt: 1000), images: [])
        let checkpoint = AgentRecoveryStore.Checkpoint(sessionID: "stub-session", active: false, items: [queued], pending: [],
                                                       paused: false, mode: .oneAtATime, attempts: 2)
        if savedRecovery { try store(h).save(checkpoint, for: pi.agent.id) }
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        restarted.server.setHiddenSlashCommands(["disabled"])
        let gate = restarted.dir.appendingPathComponent("history-ready")
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_HISTORY_FAILURE_GATE": gate.path])
        let degraded = try await restored.snapshot { $0.clips?.history == true }
        #expect(try await restored.send("/disabled", from: degraded).failureCode == "unsupported")
        #expect(try await restored.send("", from: degraded).failureCode == "invalid")
        if savedRecovery {
            #expect(try store(restarted).checkpoint(for: pi.agent.id) == checkpoint, "Rejected commands cannot reset attempts or discard the old queue")
        }
        let result = try await restored.send("new authorized input", from: degraded)
        if savedRecovery {
            #expect(result.failureCode == "native_starting")
            #expect(try store(restarted).checkpoint(for: pi.agent.id) == checkpoint)
            #expect(restored.stdin("prompt").isEmpty)
        } else {
            #expect(result.failureCode == nil, "No saved recovery: preserve ordinary degraded-history sends")
            _ = try await restored.waitForStdin("prompt")
        }
        FileManager.default.createFile(atPath: gate.path, contents: nil)
        _ = try await restored.snapshot { $0.clips?.history != true }
        if savedRecovery {
            #expect(try await restored.waitForStdin("prompt")["message"] as? String == "old saved work")
            let idle = try await restored.snapshot { !$0.running && $0.queue?.items.isEmpty != false }
            #expect(try await restored.send("new authorized input", from: idle).failureCode == nil)
            #expect(try await restored.waitForStdin("prompt", count: 2)["message"] as? String == "new authorized input")
        }
    }

    @Test(arguments: [false, true])
    func stopAlsoCancelsRecoveryWhileHistoryIsUnavailable(reserved: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("slow", from: try await pi.ready())
        let working = try await pi.snapshot { $0.running }
        _ = try await pi.send("old queued work", from: working)
        h.stop(keepFiles: true)
        if reserved {
            var saved = try #require(try store(h).checkpoint(for: pi.agent.id))
            saved.operationID = UUID()
            saved.token = String(repeating: "a", count: 64)
            saved.fence = String(repeating: "b", count: 64)
            try store(h).save(saved, for: pi.agent.id)
        }
        let deferred = try ScratchServer(dir: h.dir)
        let waiting = try await resume(pi, on: deferred, env: ["STUB_PI_HISTORY_FAILURE_GATE": h.dir.appendingPathComponent("never-ready").path])
        let degraded = try await waiting.snapshot { $0.clips?.history == true }
        _ = try await waiting.request(.abort(expectedSessionID: degraded.piSessionID, generation: degraded.generation, operationID: UUID()))
        let saved = try #require(try store(deferred).checkpoint(for: pi.agent.id))
        #expect(!saved.active && saved.paused && saved.items.first?.entry.text == "old queued work")
        #expect(saved.operationID == nil && saved.token == nil && saved.fence == nil)
        deferred.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let idle = try await restored.ready()
        #expect(idle.queue?.paused == true && idle.queue?.items.first?.text == "old queued work")
        #expect(restored.stdin("prompt").isEmpty && restored.stdin("resume_session").isEmpty)
        #expect(restored.stdin("get_recovery_operation").isEmpty, "Stop discards the reservation, not just its active flag")
    }

    @Test func corruptCheckpointsAreQuarantinedWithoutBlockingNewAuthorizedWork() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.send("slow", from: try await pi.ready())
        _ = try await pi.snapshot { $0.running }
        h.stop(keepFiles: true)
        let directory = h.dir.appendingPathComponent("agent-recovery")
        let original = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).first)
        let damaged = Data("{\"active\":true,\"unfinished_authorized_input\":\"preserve these bytes\"".utf8)
        try damaged.write(to: original)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let idle = try await restored.ready()
        #expect(restored.stdin("prompt").isEmpty, "Unreadable recovery cannot authorize a continuation")
        let archived = try #require(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.contains(".corrupt-") })
        #expect(try Data(contentsOf: archived) == damaged)
        #expect(try await restored.send("new authorized work", from: idle).failureCode == nil)
        #expect(try await restored.waitForStdin("prompt")["message"] as? String == "new authorized work")
        #expect(try Data(contentsOf: archived) == damaged, "A new checkpoint must not overwrite the quarantined work")
    }

    // MARK: A pi that stops on its own

    private static let heldNotice = "The agent stopped unexpectedly, so the queue is waiting."

    /// A working agent with "stay queued" behind its run, its status reported as pi's extension does.
    private func workingWithAQueue(_ h: ScratchServer, _ pi: PiAgent, _ status: ExtensionClient) async throws -> NativeThreadSnapshot {
        let idle = try await pi.ready()
        _ = try await pi.send("slow", from: idle)
        let working = try await pi.snapshot { $0.running && !$0.provisional.isEmpty }
        try status.send(.setAgentStatus(agentID: pi.agent.id, status: .working))
        try await eventually("working") { h.server.state.agents.first { $0.id == pi.agent.id }?.status == .working }
        _ = try await pi.send("stay queued", from: working)
        let live = try #require(try store(h).checkpoint(for: pi.agent.id))
        #expect(live.active && live.items.first?.entry.text == "stay queued")
        return idle
    }

    /// The exact pid of the agent's own pi, read where the server keeps it.
    private func piPID(_ h: ScratchServer, _ pi: PiAgent) async throws -> pid_t {
        try await h.server.enqueue { try #require(h.server.rpcThread(forAgent: pi.agent.id)).session.processIdentifier }
    }

    private func expectHeld(_ saved: AgentRecoveryStore.Checkpoint?, sessionID: String, items: [String]) {
        #expect(saved?.sessionID == sessionID)
        #expect(saved?.active == false && saved?.paused == true && saved?.heldAfterExit == true)
        #expect(saved?.operationID == nil && saved?.token == nil && saved?.fence == nil)
        #expect(saved?.items.map(\.entry.text) == items)
    }

    /// pi killed from outside mid-turn: the agent stays, idle, with its queue held paused. Nothing
    /// restarts pi or continues the turn (not at the next launch either), and Retry brings the
    /// same conversation back with the queue waiting.
    @Test func aPiThatStopsOnItsOwnHoldsItsQueuePausedForRetry() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let callbacks = Callbacks(h.server)
        let pi = try await PiAgent.launch(on: h)
        let status = try ExtensionClient(path: h.socketPath)
        defer { status.closeConnection() }
        let idle = try await workingWithAQueue(h, pi, status)
        #expect(await h.server.agentsNeedingStartupRecovery() == [pi.agent.id], "the live checkpoint would continue the turn")

        let pid = try await piPID(h, pi)
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("the exit") { callbacks.exited(pi.sessionID) }
        let exit = try #require(callbacks.sessionExits.current[pi.sessionID])
        #expect(exit.keepsAgent && exit.code == nil)
        #expect(exit.startProblem?.kind == .stopped && exit.startProblem?.signal == 9 && exit.startProblem?.exitCode == nil)
        try await eventually("the agent to read idle") { h.server.state.agents.first { $0.id == pi.agent.id }?.status == .idle }
        #expect(h.server.state.agents.contains { $0.id == pi.agent.id })
        #expect(await h.server.agentsNeedingStartupRecovery().isEmpty)
        expectHeld(try store(h).checkpoint(for: pi.agent.id), sessionID: idle.piSessionID, items: ["stay queued"])
        try await eventually("no recovery write in flight") { try await h.server.enqueue { h.server.recoveryWritesInFlight == 0 } }
        expectHeld(try store(h).checkpoint(for: pi.agent.id), sessionID: idle.piSessionID, items: ["stay queued"])

        // Retry, as the app does: it retires the dead session, then binds the pi it starts.
        await h.server.retireSession(sessionID: pi.sessionID)
        await h.server.retryStart(sessionID: pi.sessionID)
        let retried = try await resumeAfterRetry(pi, on: h)
        let back = try await retried.snapshot("the queue to come back") { $0.queue?.items.isEmpty == false }
        #expect(back.startProblem == nil && back.piSessionID == idle.piSessionID)
        #expect(back.queue?.paused == true && back.queue?.items.map(\.text) == ["stay queued"])
        #expect(back.queue?.notice == Self.heldNotice)
        #expect(!back.running)
        #expect(retried.stdin("prompt").isEmpty && retried.stdin("resume_session").isEmpty, "the turn is not continued, nor the queue sent")
        #expect(await h.server.agentsNeedingStartupRecovery().isEmpty)
    }

    /// The held checkpoint outlives the app: the next launch starts the thread like any other and
    /// continues nothing.
    @Test func aHeldCheckpointContinuesNothingAtTheNextLaunch() async throws {
        let h = try ScratchServer.fresh()
        let callbacks = Callbacks(h.server)
        let pi = try await PiAgent.launch(on: h)
        let status = try ExtensionClient(path: h.socketPath)
        defer { status.closeConnection() }
        let idle = try await workingWithAQueue(h, pi, status)
        let pid = try await piPID(h, pi)
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("the exit") { callbacks.exited(pi.sessionID) }
        try await eventually("no recovery write in flight") { try await h.server.enqueue { h.server.recoveryWritesInFlight == 0 } }
        h.stop(keepFiles: true)
        expectHeld(try store(h).checkpoint(for: pi.agent.id), sessionID: idle.piSessionID, items: ["stay queued"])

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        #expect(await restarted.server.agentsNeedingStartupRecovery().isEmpty)
        let restored = try await resume(pi, on: restarted)
        let back = try await restored.snapshot("the queue to come back") { $0.queue?.items.isEmpty == false }
        #expect(back.queue?.paused == true && back.queue?.notice == Self.heldNotice && !back.running)
        #expect(restored.stdin("prompt").isEmpty && restored.stdin("resume_session").isEmpty)
    }

    /// A pi that served but stops before the saved work was restored (its history could not be read)
    /// holds that saved checkpoint: the queue stays, paused, and the turn is not continued.
    @Test func aPiThatStopsBeforeItsSavedWorkWasRestoredHoldsThatCheckpoint() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        let status = try ExtensionClient(path: h.socketPath)
        let idle = try await workingWithAQueue(h, pi, status)
        status.closeConnection()
        let saved = try #require(try store(h).checkpoint(for: pi.agent.id))
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let callbacks = Callbacks(restarted.server)
        let held = try await resume(pi, on: restarted, env: ["STUB_PI_HISTORY_FAILURE_GATE": h.dir.appendingPathComponent("never-ready").path])
        _ = try await held.snapshot { $0.clips?.history == true }
        try await restarted.server.enqueue {
            let thread = try #require(restarted.server.rpcThread(forAgent: pi.agent.id))
            #expect(thread.restoringRecovery && thread.recoveryAtLaunch == saved, "the saved work is not restored yet")
        }

        let pid = try await piPID(restarted, held)
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("the exit") { callbacks.exited(held.sessionID) }
        try await eventually("the held checkpoint") { try store(restarted).checkpoint(for: pi.agent.id)?.heldAfterExit == true }
        expectHeld(try store(restarted).checkpoint(for: pi.agent.id), sessionID: idle.piSessionID, items: ["stay queued"])
        #expect(await restarted.server.agentsNeedingStartupRecovery().isEmpty)
        #expect(held.stdin("prompt").isEmpty && held.stdin("resume_session").isEmpty)
    }

    /// A send pi never answered fails when pi goes, which stages a recovery write; and a staged
    /// write that lands after the exit is refused, then retried in place. None of it may put the
    /// live checkpoint, still active, over the held one.
    @Test func aRecoveryWriteInFlightAtTheExitNeverReplacesTheHeldCheckpoint() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let callbacks = Callbacks(h.server)
        let pi = try await PiAgent.launch(on: h)
        let status = try ExtensionClient(path: h.socketPath)
        defer { status.closeConnection() }
        let idle = try await workingWithAQueue(h, pi, status)
        let queued = try await pi.snapshot { $0.queue?.items.count == 1 }
        let steer = Task { try? await pi.send("hang", delivery: .steer, from: queued) }
        try await eventually("the steer to reach pi") { pi.stdin().contains { $0["message"] as? String == "hang" } }

        let pid = try await piPID(h, pi)
        #expect(kill(pid, SIGKILL) == 0)
        try await eventually("the exit") { callbacks.exited(pi.sessionID) }
        _ = await steer.value
        try await eventually("no recovery write in flight") { try await h.server.enqueue { h.server.recoveryWritesInFlight == 0 } }
        expectHeld(try store(h).checkpoint(for: pi.agent.id), sessionID: idle.piSessionID, items: ["stay queued"])
        #expect(await h.server.agentsNeedingStartupRecovery().isEmpty)
    }

    @Test func aCheckpointForAnotherConversationNeverRuns() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        _ = try await pi.ready()
        h.stop(keepFiles: true)
        try store(h).save(.init(sessionID: "different-session", active: true, items: [], pending: [], paused: false,
                               mode: .oneAtATime), for: pi.agent.id)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        _ = try await restored.ready()
        #expect(restored.stdin("prompt").isEmpty)
        #expect(try store(restarted).checkpoint(for: pi.agent.id) == nil)
    }
}
