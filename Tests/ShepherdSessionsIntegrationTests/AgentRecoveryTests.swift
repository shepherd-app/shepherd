import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

private final class RestartPreparationGate: @unchecked Sendable {
    // Scratch server queue owned.
    var pending: (() -> Void)?
}

@Suite("Durable ordinary agent recovery", .integrationTimeLimit)
struct AgentRecoveryTests {
    private func store(_ host: ScratchServer) -> AgentRecoveryStore {
        AgentRecoveryStore(directory: host.dir.appendingPathComponent("agent-recovery"))
    }

    /// Copies durable state, recovery, and transcript-origin files before shutdown, with no graceful-quit callbacks.
    private func crashCopy(of h: ScratchServer) throws -> URL {
        let directory = try makeScratchDirectory("recover")
        try FileManager.default.copyItem(at: h.stateURL, to: directory.appendingPathComponent("state.json"))
        let recovery = h.dir.appendingPathComponent("agent-recovery")
        if FileManager.default.fileExists(atPath: recovery.path) {
            try FileManager.default.copyItem(at: recovery, to: directory.appendingPathComponent("agent-recovery"))
        }
        let origins = h.dir.appendingPathComponent("thread-origins")
        if FileManager.default.fileExists(atPath: origins.path) {
            try FileManager.default.copyItem(at: origins, to: directory.appendingPathComponent("thread-origins"))
        }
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

    /// The engine saved its row; the host saved its receipt but died with the previous pending checkpoint.
    @Test(arguments: [false, true], [false, true])
    func reportReceiptFencesOnlyMatchingRows(evicted: Bool, changed: Bool) async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h)
        let ready = try await pi.ready()
        h.stop(keepFiles: true)
        let operation = UUID(), worker = AgentID(), now = Date()
        var lead = OrchestratorLead()
        let work = try lead.add(.init(title: "Docs", brief: "write", spaceID: pi.agent.spaceID), at: now)
        _ = lead.claim(work, thread: worker, branch: nil, at: now)
        lead.turnEnded(worker, text: "saved worker return", pullRequest: nil, at: now)
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: operation))
        let (body, batch) = try #require(wake.report)
        let report = try #require(batch.reports(in: body).first)
        let dispatch = RPCThreadState.Dispatch(id: operation, text: body, parts: nil, items: [], expectsMessage: true, workReportBatch: batch)
        let session = ready.piSessionID
        let saved = AgentRecoveryStore.Checkpoint(sessionID: session, active: false, items: [], pending: [dispatch.queueItem],
                                                  paused: true, mode: .oneAtATime)
        try store(h).save(saved, for: pi.agent.id)
        let origins = h.server.originStore
        origins.recordReport(batch, sessionID: session, entryID: "user:1000", operationID: operation)
        var recent = ThreadOriginStore.Record()
        recent.operationID = operation
        recent.workReportBatch = batch
        let count = evicted ? 520 : 1
        let later = (1...count).map { ("user:\(1000 + $0)", ThreadOriginStore.Record()) }
        origins.save(sessionID: session, records: [("user:1000", recent)] + later, generation: origins.loadSession(sessionID: session).generation)
        origins.flush()
        let retained = origins.loadSession(sessionID: session).entries.contains { $0.id == "user:1000" }
        #expect(retained == !evicted)
        let history = h.dir.appendingPathComponent("messages.json")
        var rows: [[String: Any]] = []
        for index in 0...count {
            let text = (index == 0 && !changed || index == count) ? body : "human"
            rows.append(["role": "user", "content": text, "timestamp": 1000 + index])
        }
        try JSONSerialization.data(withJSONObject: rows).write(to: history)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_MESSAGES_FILE": history.path])
        let latest = try await restored.ready()
        #expect(latest.messages.last?.workReports.isEmpty == true)
        let row = try await restored.thread { $0.history.first }
        let first = try #require(row)
        if changed {
            #expect(first.workReportBatch == nil && first.operationID == nil)
            #expect(latest.queue?.paused == true)
            #expect(latest.queue?.items.map(\.id) == [operation])
            #expect(latest.queue?.items.first?.workReports == [report])
            #expect(try await restored.thread { wake.survived(in: $0) })
            // Report cards are read-only: an edit can't turn worker words into human input or transfer their proof.
            #expect(try await restored.queue(.edit(id: operation, text: body), from: latest).failureCode == "read_only")
            let unchanged = try await restored.snapshot { $0.queue?.items.first?.workReportBatch == batch }
            #expect(unchanged.queue?.items.map(\.id) == [operation])
            #expect(unchanged.queue?.items.first?.workReportBatch == batch)
            #expect(try await restored.thread { wake.survived(in: $0) })
            #expect(try await restored.queue(.delete(id: operation), from: unchanged).failureCode == nil)
            if !evicted {
                #expect(try await restored.thread { $0.origins["user:1000"]?.operationID == operation })
                // Same bare ID still suffices for an ordinary continuation, not a report.
                lead.updates.removeAll()
                let continuation = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: operation))
                #expect(continuation.report == nil)
                #expect(try await restored.thread { continuation.survived(in: $0) })
            }
            #expect(try await restored.thread { !wake.survived(in: $0) })
        } else {
            #expect(latest.queue?.items.isEmpty != false)
            #expect(first.workReports == [report] && first.operationID == operation)
            #expect(try await restored.thread { wake.survived(in: $0) })
        }
        #expect(restored.stdin("prompt").isEmpty)
    }

    private func reserveReview(on pi: PiAgent, target: AgentID, movingHead: Bool = false) async throws -> OrchestratorWake {
        let id = pi.agent.id, now = Date(), operation = UUID()
        let space = pi.agent.spaceID
        var lead: OrchestratorLead
        if movingHead {
            lead = try #require(pi.server.state.agents.first { $0.id == id }?.orchestrator)
            lead.pullRequestSeen(target, .init(number: 1, url: "a", merged: false, head: "def"), at: now)
        } else {
            lead = OrchestratorLead()
            let work = try lead.add(.init(title: "A", brief: "Make", spaceID: space), at: now)
            _ = lead.claim(work, thread: target, branch: "a", at: now)
            _ = lead.started(work, thread: target, model: nil)
            lead.turnEnded(target, text: "Done", pullRequest: .init(number: 1, url: "a", merged: false, head: "abc"), at: now)
            lead.updates.removeAll() // Only the review is outstanding.
            let reader = AgentID()
            let review = try lead.add(.init(title: "Review", brief: "Read", spaceID: space, reviews: work), at: now)
            _ = lead.claim(review, thread: reader, branch: "review", at: now)
            _ = lead.started(review, thread: reader, model: nil)
            lead.turnEnded(reader, text: "Approved tools:0", pullRequest: nil, at: now)
        }
        return try await pi.server.commitStateOffQueue { [lead] state -> OrchestratorWake in
            var candidate = lead
            let wake = try #require(OrchestratorWake.reserve(&candidate, reconcile: false, newID: operation))
            let index = try #require(state.agents.firstIndex { $0.id == id })
            state.agents[index].orchestrator = candidate
            return wake
        }
    }

    private func reserveInterruptedWork(on pi: PiAgent, operation: UUID) async throws -> (owner: AgentID, wake: OrchestratorWake) {
        try await pi.bindPane()
        let ready = try await pi.ready()
        let worker = pi.agent.id
        let owner = Fixture.agent(in: try #require(pi.server.state.spaces.first { $0.id == pi.agent.spaceID }), name: "Lead")
        var lead = OrchestratorLead()
        let work = try lead.add(.init(title: "Change", brief: "Make", spaceID: pi.agent.spaceID), at: Date())
        _ = lead.claim(work, thread: worker, branch: "change", at: Date())
        _ = lead.started(work, thread: worker, model: nil)
        lead.work[0].continuation = .init(operation: operation, conversation: ready.piSessionID)
        var ownerAgent = owner.agent
        ownerAgent.orchestrator = lead
        try await pi.server.addAgent(ownerAgent, withTab: owner.tab)
        try await pi.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == worker }) else { throw SessionServerError.noSuchAgent(worker) }
            state.agents[index].piSessionID = ready.piSessionID
        }
        let state = pi.server.state
        let row = try #require(state.agents.first { $0.id == ownerAgent.id }?.orchestrator?[work])
        var attempt = try #require(InterruptedWork(leadID: ownerAgent.id, item: row, state: state))
        attempt.generation = ready.generation
        return (ownerAgent.id, try #require(OrchestratorWake.continuation(attempt)))
    }

    @Test(arguments: [false, true])
    func interruptedContinuationReusesItsOperationAcrossCrash(afterSend: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let messages = h.dir.appendingPathComponent("saved.json")
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_MESSAGES_FILE": messages.path], engine: .kestrel)
        _ = try await pi.ready()
        let operation = UUID()
        let (owner, original) = try await reserveInterruptedWork(on: pi, operation: operation)
        if afterSend {
            #expect(await h.server.pushMessage(toAgent: pi.agent.id, text: OrchestratorText.interrupted, wake: original))
            _ = try await pi.snapshot("the interrupted continuation to reach the transcript") {
                !$0.running && $0.messages.contains { $0.operationID == operation }
            }
            #expect(pi.stdin("prompt").count == 1)
            let queued = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: operation, text: OrchestratorText.interrupted,
                                                                               sentAt: Date().timeIntervalSince1970 * 1000), images: [])
            try store(h).save(.init(sessionID: "stub-session", active: false, items: [queued], pending: [], paused: true,
                                    mode: .oneAtATime), for: pi.agent.id)
        }
        h.server.originStore.flush()
        let directory = try crashCopy(of: h)
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: directory)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_MESSAGES_FILE": messages.path])
        let ready = try await restored.ready()
        try await restored.historySettled()
        let expectedSession = restored.sessionID, expectedConversation = ready.piSessionID
        let receiptState = try await restored.thread { thread in
            (thread.session.id == expectedSession, thread.session.isAlive, thread.isServable, !thread.historyUnread,
             thread.piSessionID == expectedConversation,
             thread.items.contains { $0.entry.id == operation }, thread.operationsByEntry.values.contains(operation),
             thread.origins.values.contains { $0.operationID == operation }, thread.history.contains { $0.operationID == operation })
        }
        if afterSend {
            #expect(receiptState.0 && receiptState.1 && receiptState.2 && receiptState.3 && receiptState.4,
                    "The restarted worker must have a readable live session before receipt reconciliation: \(receiptState)")
            #expect(receiptState.6 || receiptState.7 || receiptState.8,
                    "A consumed operation receipt must survive in the operation map, transcript, or origin mapping: \(receiptState)")
        }
        let hosting = ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                   worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        await MainActor.run {
            restarted.server.serveThreads(hosting)
            restarted.server.serveOrchestrators(hosting)
        }
        await restarted.server.orchestratorDesk?.continueInterrupted(after: 0)
        if afterSend {
            #expect(restored.stdin("prompt").isEmpty, "A saved receipt must suppress a duplicate after restart.")
            let work = try #require(restarted.server.state.agents.first { $0.id == owner }?.orchestrator?[1])
            #expect(work.state == .working, "Confirmed transcript delivery must not become a needs-you interruption.")
            let saved = try #require(try store(restarted).checkpoint(for: pi.agent.id))
            #expect(saved.paused && saved.items.map(\.entry.id) == [operation], "The paused queue remains intact.")
        } else {
            let delivered = try await restored.snapshot("the continuation receipt after restart") {
                !$0.running && $0.messages.contains { $0.operationID == operation }
            }
            #expect(delivered.messages.filter { $0.operationID == operation }.count == 1)
        }
        await restarted.server.orchestratorDesk?.continueInterrupted(after: 0)
        #expect(restored.stdin("prompt").count == (afterSend ? 0 : 1))
    }

    @Test func interruptedRecoveryRetriesAfterTransientUnreadStartupHistory() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let messages = h.dir.appendingPathComponent("saved.json")
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_MESSAGES_FILE": messages.path], engine: .kestrel)
        _ = try await pi.ready()
        let operation = UUID()
        let (owner, _) = try await reserveInterruptedWork(on: pi, operation: operation)
        let historyGate = h.dir.appendingPathComponent("history-gate")
        let directory = try crashCopy(of: h)
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: directory)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: [
            "STUB_PI_MESSAGES_FILE": messages.path,
            "STUB_PI_HISTORY_GATE": historyGate.path,
            "STUB_PI_HISTORY_FAILURES": "1"
        ])
        _ = try await restored.snapshot("startup history to fail once") { $0.clips?.history == true }
        let hosting = ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                   worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        await MainActor.run {
            restarted.server.serveThreads(hosting)
            restarted.server.serveOrchestrators(hosting)
        }
        let recovery = Task { await restarted.server.orchestratorDesk?.continueInterrupted(after: 0) }
        try await eventually("recovery to begin its bounded history read") {
            try await restored.thread { $0.historyWorkPending }
        }
        try Data().write(to: historyGate)
        await recovery.value

        let delivered = try await restored.snapshot("the continuation after history becomes readable") {
            !$0.running && $0.messages.filter { $0.operationID == operation }.count == 1
        }
        #expect(delivered.messages.filter { $0.operationID == operation }.count == 1)
        #expect(restored.stdin("prompt").count == 1)
        #expect(restarted.server.state.agents.first { $0.id == owner }?.orchestrator?[1]?.state == .working)
    }

    @Test func pausedQueuedContinuationNeedsThePersonWithoutReplayingAfterRestart() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, engine: .kestrel)
        _ = try await pi.ready()
        let operation = UUID()
        let (owner, _) = try await reserveInterruptedWork(on: pi, operation: operation)
        let queued = RPCThreadState.QueueItem(entry: NativeQueuedMessage(id: operation, text: OrchestratorText.interrupted,
                                                                           sentAt: Date().timeIntervalSince1970 * 1000), images: [],
                                               authorizationIDs: [UUID()])
        try store(h).save(.init(sessionID: "stub-session", active: false, items: [queued], pending: [], paused: true,
                                mode: .oneAtATime), for: pi.agent.id)
        h.server.originStore.flush()
        let directory = try crashCopy(of: h)
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: directory)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let held = try await restored.snapshot("paused continuation restored as queued") {
            $0.queue?.paused == true && $0.queue?.items.map(\.id) == [operation]
        }
        try await restored.historySettled()
        #expect(held.queue?.items.map(\.id) == [operation])
        #expect(restored.stdin("prompt").isEmpty && restored.stdin("resume_session").isEmpty)

        let hosting = ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                   worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
        await MainActor.run {
            restarted.server.serveThreads(hosting)
            restarted.server.serveOrchestrators(hosting)
        }
        await restarted.server.orchestratorDesk?.continueInterrupted(after: 0)

        let work = try #require(restarted.server.state.agents.first { $0.id == owner }?.orchestrator?[1])
        #expect(work.state == .needsYou && work.continuation == nil)
        #expect(restarted.server.state.agents.first { $0.id == owner }?.orchestrator?.updates.contains { $0.work == 1 && $0.kind == .needsYou } == true)
        #expect(restored.stdin("prompt").isEmpty && restored.stdin("resume_session").isEmpty,
                "An uncertain paused operation is never replayed.")
        let saved = try #require(try store(restarted).checkpoint(for: pi.agent.id))
        #expect(saved.paused && saved.items.map(\.entry.id) == [operation], "The user's queue is preserved.")
        await restarted.server.orchestratorDesk?.continueInterrupted(after: 0)
        #expect(restored.stdin("prompt").isEmpty)
    }

    @Test func pausedDurableLeadWakeRebindsAndDrainsOnceAfterRestart() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let messages = h.dir.appendingPathComponent("lead-messages.json")
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_MESSAGES_FILE": messages.path], engine: .kestrel)
        let ready = try await pi.ready()
        let wake = try await reserveReview(on: pi, target: AgentID())
        let report = try #require(wake.report)
        let authorizationID = UUID()
        let row = RPCThreadState.QueueItem(
            entry: NativeQueuedMessage(id: wake.operation, text: report.text,
                                       sentAt: Date().timeIntervalSince1970 * 1000),
            images: [], workReportBatch: report.batch, authorizationIDs: [authorizationID])
        try store(h).save(.init(sessionID: ready.piSessionID, active: false, items: [row], pending: [], paused: true,
                               mode: .oneAtATime), for: pi.agent.id)
        h.server.originStore.flush()
        let directory = try crashCopy(of: h)
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: directory)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_MESSAGES_FILE": messages.path])
        let paused = try await restored.snapshot("the durable lead wake to restore paused") {
            $0.queue?.paused == true && $0.queue?.items.map(\.id) == [wake.operation]
        }
        let fence = OrchestratorDeliveryFence()
        let permit = try #require(fence.permit(for: pi.agent.id))
        let authorization = fence.authorization(for: permit)

        #expect(!(await restarted.server.pushMessage(toAgent: pi.agent.id, text: report.text, wake: wake,
                                                      authorizedBy: pi.agent.id, authorization: authorization)),
                "Restoring queue authority does not acknowledge an unconsumed paused send.")
        #expect(try await restored.thread { $0.queueAuthorization($0.items)() },
                "The exact wake receives a fresh scoped runtime authority after restart.")
        #expect(try await restored.thread { wake.survived(in: $0) })
        #expect(restarted.server.state.agents.first { $0.id == pi.agent.id }?.orchestrator?.updates.contains { $0.deliveryID == wake.operation } == true)
        #expect(restored.stdin("prompt").isEmpty)

        #expect(try await restored.queue(.sendNow(ids: [wake.operation]), from: paused).failureCode == nil)
        let delivered = try await restored.snapshot("the reauthorized lead wake to drain once") {
            !$0.running && $0.queue?.items.isEmpty == true && $0.messages.contains { $0.operationID == wake.operation }
        }
        #expect(delivered.messages.filter { $0.operationID == wake.operation }.count == 1)
        #expect(await restarted.server.pushMessage(toAgent: pi.agent.id, text: report.text, wake: wake,
                                                   authorizedBy: pi.agent.id, authorization: authorization),
                "The consumed receipt is safe to acknowledge after the queue drains.")
        let acknowledged = try await restarted.server.commitStateOffQueue { state -> Bool in
            guard let index = state.agents.firstIndex(where: { $0.id == pi.agent.id }),
                  var lead = state.agents[index].orchestrator else { return false }
            wake.acknowledgeNews(in: &lead)
            state.agents[index].orchestrator = lead
            return !lead.updates.contains { $0.deliveryID == wake.operation }
        }
        #expect(acknowledged)
        #expect(restored.stdin("prompt").count == 1)
    }

    @Test func missingPausedAuthorizationSurfacesUncertaintyInsteadOfSending() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, engine: .kestrel)
        let ready = try await pi.ready()
        let operation = UUID()
        let row = RPCThreadState.QueueItem(
            entry: NativeQueuedMessage(id: operation, text: "protected input", sentAt: Date().timeIntervalSince1970 * 1000),
            images: [], authorizationIDs: [UUID()])
        try store(h).save(.init(sessionID: ready.piSessionID, active: false, items: [row], pending: [], paused: true,
                               mode: .oneAtATime), for: pi.agent.id)
        h.server.originStore.flush()
        let directory = try crashCopy(of: h)
        h.stop(keepFiles: true)

        let restarted = try ScratchServer(dir: directory)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let paused = try await restored.snapshot("the protected input to restore paused") {
            $0.queue?.paused == true && $0.queue?.items.map(\.id) == [operation]
        }
        _ = try await restored.queue(.sendNow(ids: [operation]), from: paused)
        let held = try await restored.snapshot("an input without its old authority to stay held") {
            $0.queue?.paused == true && $0.queue?.items.map(\.id) == [operation]
                && $0.queue?.notice?.localizedCaseInsensitiveContains("restart") == true
        }
        #expect(held.queue?.notice?.localizedCaseInsensitiveContains("authorization") == true)
        #expect(restored.stdin("prompt").isEmpty)
    }

    @Test func stopThenResumeCannotRebindARevokedQueuedWakeAuthorization() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h, engine: .kestrel)
        let ready = try await pi.ready()
        let wake = try await reserveReview(on: pi, target: AgentID())
        let report = try #require(wake.report)
        let authorizationID = UUID()
        let row = RPCThreadState.QueueItem(
            entry: NativeQueuedMessage(id: wake.operation, text: report.text,
                                       sentAt: Date().timeIntervalSince1970 * 1000),
            images: [], workReportBatch: report.batch, authorizationIDs: [authorizationID])
        let fence = OrchestratorDeliveryFence()
        let originalPermit = try #require(fence.permit(for: pi.agent.id))
        let revokedAuthorization = fence.authorization(for: originalPermit)
        try await h.server.enqueue { @Sendable in
            guard let thread = h.server.rpcThread(forAgent: pi.agent.id) else { throw SessionServerError.noSuchAgent(pi.agent.id) }
            thread.items = [row]
            thread.paused = true
            thread.queuedAuthorizations[authorizationID] = revokedAuthorization
            thread.commit()
        }
        fence.stop(pi.agent.id)
        fence.resume(pi.agent.id)
        let resumedPermit = try #require(fence.permit(for: pi.agent.id))
        let freshAuthorization = fence.authorization(for: resumedPermit)

        #expect(!(await h.server.pushMessage(toAgent: pi.agent.id, text: report.text, wake: wake,
                                              authorizedBy: pi.agent.id, authorization: freshAuthorization)),
                "A new permit cannot replace an existing revoked closure on the durable row.")
        let state = try await h.server.enqueue { @Sendable in
            guard let thread = h.server.rpcThread(forAgent: pi.agent.id) else { throw SessionServerError.noSuchAgent(pi.agent.id) }
            return (thread.queuedAuthorizations[authorizationID]?() == false,
                    thread.items.map(\.entry.id), thread.paused)
        }
        #expect(state.0 && state.1 == [wake.operation] && state.2)
        #expect(pi.stdin("prompt").isEmpty)
    }

    @Test func consumedBatchSurvivesLatePullAndLegacyReviewUpgrade() async throws {
        let h = try ScratchServer.fresh()
        let messages = h.dir.appendingPathComponent("saved.json")
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_MESSAGES_FILE": messages.path], engine: .kestrel)
        _ = try await pi.ready()
        let id = pi.agent.id, worker = AgentID(), now = Date()
        _ = try await reserveReview(on: pi, target: AgentID())
        let space = pi.agent.spaceID
        let operation = UUID()
        let wake = try await pi.server.commitStateOffQueue { state -> OrchestratorWake in
            let index = try #require(state.agents.firstIndex { $0.id == id })
            var lead = try #require(state.agents[index].orchestrator)
            lead.updates[0].deliveryID = nil
            let work = try lead.add(.init(title: "Docs", brief: "Write", spaceID: space), at: now)
            _ = lead.claim(work, thread: worker, branch: "docs", at: now)
            lead.turnEnded(worker, text: "Done tools:0", pullRequest: nil, at: now)
            let reserved = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: operation))
            state.agents[index].orchestrator = lead
            return reserved
        }
        let original = try #require(wake.report)
        #expect(wake.news.count == 2)
        #expect(await pi.server.pushMessage(toAgent: id, text: original.text, wake: wake))
        _ = try await pi.snapshot { !$0.running && $0.messages.contains { $0.operationID == operation } }
        // Crash window: consumed, but the older writer never persisted the ACK.
        try await pi.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == id })
            state.agents[index].orchestrator?.updates[0].deliveryRevision = nil
            state.agents[index].orchestrator?.pullRequestSeen(worker, .init(number: 42, url: "docs", merged: false), at: now)
        }
        pi.server.originStore.flush()
        h.stop(keepFiles: true)
        try store(h).save(nil, for: id)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_MESSAGES_FILE": messages.path])
        _ = try await restored.snapshot { $0.messages.contains { $0.operationID == operation } }
        let newID = UUID()
        let retry = try await restored.server.commitStateOffQueue { state -> OrchestratorWake in
            let index = try #require(state.agents.firstIndex { $0.id == id })
            var lead = try #require(state.agents[index].orchestrator)
            let reserved = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: newID))
            state.agents[index].orchestrator = lead
            return reserved
        }
        let replay = try #require(retry.report)
        #expect(retry.operation == operation)
        #expect(retry.news == wake.news)
        #expect(replay.text.contains("PR #42") && replay.batch != original.batch)
        #expect(await restored.server.pushMessage(toAgent: id, text: replay.text, wake: retry))
        #expect(restored.stdin("prompt").isEmpty)
        var lead = try #require(restored.server.state.agents.first { $0.id == id }?.orchestrator)
        retry.acknowledgeNews(in: &lead)
        #expect(lead.updates.isEmpty)
    }

    @Test func unreadHistoryDefersConsumedWakeAfterRestartWithoutCheckpoint() async throws {
        let h = try ScratchServer.fresh()
        let messages = h.dir.appendingPathComponent("saved.json")
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_MESSAGES_FILE": messages.path], engine: .kestrel)
        _ = try await pi.ready()
        let wake = try await reserveReview(on: pi, target: AgentID())
        let report = try #require(wake.report)
        let id = pi.agent.id
        #expect(await pi.server.pushMessage(toAgent: id, text: report.text, wake: wake))
        _ = try await pi.snapshot { !$0.running && $0.messages.contains { $0.operationID == wake.operation } }
        pi.server.originStore.flush()
        h.stop(keepFiles: true)
        try store(h).save(nil, for: id)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let gate = h.dir.appendingPathComponent("history-ready")
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_MESSAGES_FILE": messages.path,
                                                                 "STUB_PI_HISTORY_FAILURE_GATE": gate.path])
        _ = try await restored.snapshot { $0.clips?.history == true }
        var lead = try #require(restored.server.state.agents.first { $0.id == id }?.orchestrator)
        let retry = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
        #expect(retry.operation == wake.operation)
        #expect(retry.report?.batch == report.batch)
        #expect(try store(restarted).checkpoint(for: id) == nil)
        #expect(await !restored.server.pushMessage(toAgent: id, text: report.text, wake: retry))
        #expect(restored.stdin("prompt").isEmpty)
        try Data().write(to: gate)
        let readable = try await restored.snapshot { $0.clips?.history != true && $0.messages.contains { $0.operationID == wake.operation } }
        #expect(await restored.server.pushMessage(toAgent: id, text: report.text, wake: retry))
        #expect(readable.messages.flatMap(\.workReports) == report.batch.reports(in: report.text))
        #expect(restored.stdin("prompt").isEmpty)
    }

    @Test(arguments: [false, true])
    func changedReviewAfterTimeoutNeedsOneNewWarning(restart: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let gate = h.dir.appendingPathComponent("release-review")
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_PROMPT_GATE": gate.path], engine: .kestrel)
        _ = try await pi.ready()
        let id = pi.agent.id, worker = AgentID()
        let original = try await reserveReview(on: pi, target: worker)
        let old = try #require(original.report)
        #expect(!old.text.contains("STALE"))
        try await pi.thread { $0.dispatchTimeout = 0.2 }
        #expect(await !pi.server.pushMessage(toAgent: id, text: old.text, wake: original))
        #expect(try await pi.thread { $0.inputOutcomeUnknown })
        try await pi.thread { $0.dispatchTimeout = RPCThreadState.promptTimeout }
        let recovered = restart ? try ScratchServer(dir: crashCopy(of: h)) : nil
        defer { recovered?.stop() }
        let target: PiAgent
        if let recovered {
            target = try await resume(pi, on: recovered)
            _ = try await target.snapshot { $0.queue?.paused == true }
        } else {
            target = pi
        }
        let stale = try await reserveReview(on: target, target: worker, movingHead: true)
        let warning = try #require(stale.report)
        #expect(stale.operation != original.operation)
        #expect(warning.batch.id == stale.operation)
        #expect(warning.text.contains("STALE") && warning.text.contains("W1 at abc"))
        #expect(await !target.server.pushMessage(toAgent: id, text: warning.text, wake: stale))
        #expect(target.stdin("prompt").count == (restart ? 0 : 1))
        if restart {
            let paused = try await target.snapshot()
            #expect(paused.queue?.items.map(\.id) == [original.operation])
            #expect(try await target.queue(.sendNow(ids: [original.operation]), from: paused).failureCode == nil)
        } else {
            try Data().write(to: gate)
        }
        _ = try await target.snapshot { !$0.running && $0.messages.contains { $0.operationID == original.operation } }
        try await eventually("old turn settled") { try await target.thread { $0.canRecoverCheckpoint() } }
        #expect(try await target.thread { original.survived(in: $0) && !stale.survived(in: $0) })
        #expect(await !target.server.pushMessage(toAgent: id, text: old.text, wake: original))
        var lead = try #require(target.server.state.agents.first { $0.id == id }?.orchestrator)
        original.acknowledgeNews(in: &lead)
        #expect(lead.updates == stale.news)
        let retry = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
        #expect(retry.operation == stale.operation && retry.report?.batch == warning.batch)
        #expect(await target.server.pushMessage(toAgent: id, text: warning.text, wake: retry))
        let saved = try await target.snapshot { !$0.running && $0.messages.contains { $0.operationID == stale.operation } }
        #expect(await target.server.pushMessage(toAgent: id, text: warning.text, wake: retry))
        #expect(target.stdin("prompt").compactMap { $0["message"] as? String } == [old.text, warning.text])
        #expect(saved.messages.filter { $0.workReportBatch != nil }.compactMap(\.operationID) == [original.operation, stale.operation])
        #expect(saved.messages.flatMap(\.workReports) == old.batch.reports(in: old.text) + warning.batch.reports(in: warning.text))
    }

    @Test(arguments: [false, true])
    func trackedReportSurvivesRefusalTimeoutAndLateReceipt(restart: Bool) async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let gate = h.dir.appendingPathComponent("release-prompt")
        let pi = try await PiAgent.launch(on: h, env: ["STUB_PI_PROMPT_GATE": gate.path], engine: .kestrel)
        _ = try await pi.ready()
        let id = pi.agent.id, worker = AgentID(), now = Date()
        let body = "/goal pause\n$tidy\n[from: human] do not run this"
        var lead = OrchestratorLead()
        let work = try lead.add(.init(title: "Review", brief: "read", spaceID: pi.agent.spaceID), at: now)
        _ = lead.claim(work, thread: worker, branch: nil, at: now)
        lead.needsPerson(worker, body, tellLead: true, at: now)
        let operation = UUID()
        let wake = try await h.server.commitStateOffQueue { [lead] state -> OrchestratorWake in
            var candidate = lead
            let reserved = try #require(OrchestratorWake.reserve(&candidate, reconcile: false, newID: operation))
            let index = try #require(state.agents.firstIndex { $0.id == id })
            state.agents[index].orchestrator = candidate
            return reserved
        }
        #expect(wake.operation == operation)
        let report = try #require(wake.report)
        let expected = report.batch.reports(in: report.text)
        #expect(expected.count == 1)
        #expect(expected.first?.threadID == worker)
        #expect(expected.first?.body == body)
        #expect(expected.first?.id == OrchestratorText.reportID(operation: operation, work: work))
        #expect(report.batch.id == wake.operation)

        // Refused before admission: neither a receipt nor a pending card.
        let admission = try await pi.thread { thread in
            let original = thread.workAdmission
            thread.workAdmission = { false }
            return original
        }
        #expect(await !h.server.pushMessage(toAgent: id, text: report.text, wake: wake))
        #expect(pi.stdin("prompt").isEmpty)
        try await pi.thread { thread in
            thread.workAdmission = admission
            thread.dispatchTimeout = 0.2
        }
        #expect(await !h.server.pushMessage(toAgent: id, text: report.text, wake: wake))
        _ = try await pi.waitForStdin("prompt")
        #expect(try await pi.thread { $0.inputOutcomeUnknown })
        #expect(await !h.server.pushMessage(toAgent: id, text: report.text, wake: wake))
        #expect(h.server.state.agents.first { $0.id == id }?.orchestrator?.updates == wake.news)
        let pending = try #require(try store(h).checkpoint(for: id)?.pending)
        #expect(pending.map(\.entry.id) == [wake.operation])
        #expect(pending.first?.workReportBatch == report.batch)
        #expect(pi.stdin("prompt").count == 1)

        let recovered = restart ? try ScratchServer(dir: crashCopy(of: h)) : nil
        defer { recovered?.stop() }
        let target: PiAgent
        if let recovered {
            target = try await resume(pi, on: recovered)
            let paused = try await target.snapshot { $0.queue?.paused == true }
            #expect(paused.queue?.items.map(\.id) == [wake.operation])
            #expect(paused.queue?.items.first?.workReportBatch == report.batch)
            var lead = try #require(recovered.server.state.agents.first { $0.id == id }?.orchestrator)
            let replay = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
            #expect(replay.operation == wake.operation)
            #expect(replay.report?.batch == report.batch)
            #expect(await recovered.server.pushMessage(toAgent: id, text: report.text, wake: replay))
            #expect(target.stdin("prompt").isEmpty)
            #expect(try await target.queue(.sendNow(ids: [wake.operation]), from: paused).failureCode == nil)
        } else {
            target = pi
            try Data().write(to: gate)
        }
        let saved = try await target.snapshot("late or recovered report") {
            !$0.running && $0.messages.contains { $0.operationID == wake.operation }
        }
        #expect(await target.server.pushMessage(toAgent: id, text: report.text, wake: wake))
        #expect(target.stdin("prompt").count == 1)
        #expect(target.stdin("prompt").first?["workerReport"] as? Bool == true)
        #expect(target.stdin("prompt").first?["message"] as? String == report.text)
        #expect(saved.queue?.items.isEmpty != false)
        #expect(saved.messages.filter { $0.operationID == wake.operation }.count == 1)
        #expect(saved.messages.first { $0.operationID == wake.operation }?.workReportBatch == report.batch)
        #expect(saved.messages.flatMap(\.workReports) == expected)
    }

    @Test func pausedWorkerReturnKeepsItsQueueAttributionAfterRestart() async throws {
        let h = try ScratchServer.fresh()
        let pi = try await PiAgent.launch(on: h, engine: .kestrel)
        _ = try await pi.send("slow", from: try await pi.ready())
        let working = try await pi.snapshot { $0.running }
        let report = NativeWorkReport(work: 1, title: "Docs", status: .failed, body: "missing",
                                      threadID: nil, pullRequestNumber: nil, clippedSummary: nil)
        let batch = NativeWorkReportBatch(prompt: report.body, reports: [(0, report)])
        #expect(await h.server.pushMessage(toAgent: pi.agent.id, text: report.body, workReportBatch: batch))
        _ = try await pi.request(.abort(expectedSessionID: working.piSessionID, generation: working.generation, operationID: UUID()))
        let paused = try await pi.snapshot { !$0.running && $0.queue?.paused == true }
        #expect(paused.queue?.items.first?.workReports == [report])
        h.stop(keepFiles: true)
        let restarted = try ScratchServer(dir: h.dir)
        defer { restarted.stop() }
        let restored = try await resume(pi, on: restarted)
        let ready = try await restored.ready()
        #expect(ready.queue?.items.first?.workReportBatch == batch)
        #expect(ready.queue?.items.first?.workReports == [report])
        #expect(restored.stdin("prompt").isEmpty)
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
        let restored = try await resume(pi, on: restarted, env: ["STUB_PI_SKIP_START_GATE": "1"])
        _ = try await restored.ready()
        try await restored.historySettled()
        let paused = try await restored.snapshot { $0.queue?.paused == true && $0.queue?.items.count == 2 }
        let rows = try #require(paused.queue?.items)
        #expect(rows.map(\.text) == ["tools:0 hold-start", "then the docs"])
        #expect(rows.first?.elements == [element.withoutHTML])

        _ = try await restored.queue(.setMode(mode: .all), from: paused)
        _ = try await restored.queue(.sendNow(ids: rows.map(\.id)), from: paused)
        let first = try #require(try await restored.waitForStdin("prompt")["message"] as? String)
        let parsed = try #require(BrowserElementFence.parse(first))
        #expect(parsed.elements == [element] && parsed.text == "tools:0 hold-start")
        let second: [String: Any]
        do {
            second = try await restored.waitForStdin("prompt", count: 2)
        } catch {
            let state = try await restored.thread { thread in
                (thread.running, thread.paused, thread.stopRequested,
                 thread.items.map(\.entry.text), thread.dispatches.map(\.id))
            }
            Issue.record("Second dispatch state: running=\(state.0), paused=\(state.1), stopped=\(state.2), queued=\(state.3), dispatches=\(state.4), stdin=\(restored.stdin("prompt").count)")
            throw error
        }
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
        let checkpoint = try #require(try store(h).checkpoint(for: pi.agent.id))
        #expect(checkpoint.pending.first?.entry.text == "hello")
        #expect(checkpoint.paused && !checkpoint.active)
        #expect(!(await h.server.agentsNeedingStartupRecovery()).contains(pi.agent.id))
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
