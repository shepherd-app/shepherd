import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

@Suite("W467 recovery Stop fencing", .integrationTimeLimit)
struct OrchestratorRecoveryStopFenceTests {
    private struct Setup {
        let host: ScratchServer
        let worker: PiAgent
        let lead: AgentID
        let work: Int

        func stop() { host.stop() }
    }

    private func setup(workerEngine: AgentEngine = .kestrel) async throws -> Setup {
        let host = try ScratchServer.fresh()
        do {
            let worker = try await PiAgent.launch(on: host, engine: workerEngine)
            try await worker.bindPane()
            let ready = try await worker.ready()
            try await host.server.commitStateOffQueue { state in
                let index = try #require(state.agents.firstIndex { $0.id == worker.agent.id })
                state.agents[index].piSessionID = ready.piSessionID
            }
            let owner = try await PiAgent.launch(on: host, engine: .kestrel)
            try await owner.bindPane()
            let ownerReady = try await owner.ready()
            let space = try #require(host.server.state.spaces.first { $0.id == worker.agent.spaceID })
            var orchestrator = OrchestratorLead()
            let work = try orchestrator.add(.init(title: "Recover worker", brief: "Continue the interrupted work.", spaceID: space.id), at: Date())
            let claimed = orchestrator.claim(work, thread: worker.agent.id, branch: "recovery", at: Date())
            let started = orchestrator.started(work, thread: worker.agent.id, model: nil)
            #expect(claimed && started)
            let leadRecord = orchestrator
            try await host.server.commitStateOffQueue { state in
                let index = try #require(state.agents.firstIndex { $0.id == owner.agent.id })
                state.agents[index].piSessionID = ownerReady.piSessionID
                state.agents[index].orchestrator = leadRecord
            }
            let hosting = ThreadHosting(defaults: {
                ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard,
                                       worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
            }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
            await MainActor.run {
                host.server.serveThreads(hosting)
                host.server.serveOrchestrators(hosting)
            }
            return Setup(host: host, worker: worker, lead: owner.agent.id, work: work)
        } catch {
            host.stop()
            throw error
        }
    }

    private func holdBeforePrompt(_ setup: Setup) async throws -> Locked<(() -> Void)?> {
        let pending = Locked<(() -> Void)?>(nil)
        let server = setup.host.server, worker = setup.worker.agent.id
        try await server.enqueue { @Sendable in
            server.rpcThread(forAgent: worker)?.beforePrompt = { send in pending.withValue { $0 = send } }
        }
        return pending
    }

    private func release(_ pending: Locked<(() -> Void)?>, on server: SessionServer) async throws {
        try await server.enqueue { @Sendable in
            let send = pending.withValue { value in
                let send = value
                value = nil
                return send
            }
            send?()
        }
    }

    private func stopWhileReservationSaveIsSuspended(_ setup: Setup, resumeAfterStop: Bool) async throws {
        let server = setup.host.server
        let heldFiles = DispatchSemaphore(value: 0)
        let heldStopSave = DispatchSemaphore(value: 0)
        defer { heldFiles.signal(); heldStopSave.signal() }
        server.logicalProjectFiles.async { heldFiles.wait() }

        let preparations = Locked(0)
        let stopPrepared = Locked(false)
        try await server.enqueue { @Sendable in
            server.stateWritePrepared = {
                let count = preparations.withValue { value in value += 1; return value }
                if count == 2 {
                    stopPrepared.withValue { $0 = true }
                    heldStopSave.wait()
                }
            }
        }

        let recovery = Task { await server.orchestratorDesk?.continueInterrupted(after: 0) }
        try await eventually("recovery reservation enters persistence") { preparations.current == 1 }
        #expect(server.state.agents.first { $0.id == setup.lead }?.orchestrator?[setup.work]?.continuation == nil,
                "The reservation is not visible before its suspended state write commits.")

        let stopEntered = Locked(false)
        let stopping = Task { @MainActor in
            stopEntered.withValue { $0 = true }
            try await server.stopOrchestrator(setup.lead)
        }
        try await eventually("Stop is waiting behind the suspended reservation") { stopEntered.current }
        heldFiles.signal()
        try await eventually("Stop reaches its suspended state save") { stopPrepared.current }

        let resumeEntered = Locked(false)
        var resuming: Task<Void, Error>?
        if resumeAfterStop {
            resuming = Task { @MainActor in
                resumeEntered.withValue { $0 = true }
                try await server.resumeOrchestrator(setup.lead)
            }
            try await eventually("Resume queues behind the suspended Stop save") { resumeEntered.current }
        }

        heldStopSave.signal()
        try await stopping.value
        if let resuming { try await resuming.value }
        await recovery.value
        await server.orchestratorDesk?.continueInterrupted(after: 0)

        #expect(setup.worker.stdin("prompt").isEmpty, "Stop must invalidate the reservation before persistence and Resume cannot reopen it.")
        let lead = try #require(server.state.agents.first { $0.id == setup.lead }?.orchestrator)
        #expect(lead[setup.work]?.state == .stopped)
        if resumeAfterStop { #expect(!lead.stopped) }
    }

    @Test func stopFencesReservationWhileItsSaveIsSuspended() async throws {
        let setup = try await setup()
        defer { setup.stop() }
        try await stopWhileReservationSaveIsSuspended(setup, resumeAfterStop: false)
    }

    @Test func stopThenResumeDoesNotReopenTheSuspendedReservation() async throws {
        let setup = try await setup()
        defer { setup.stop() }
        try await stopWhileReservationSaveIsSuspended(setup, resumeAfterStop: true)
    }

    @Test func reassignmentAfterReservationCannotDispatchToTheOldWorker() async throws {
        let setup = try await setup()
        defer { setup.stop() }
        let pending = try await holdBeforePrompt(setup)
        let recovery = Task { await setup.host.server.orchestratorDesk?.continueInterrupted(after: 0) }
        try await eventually("reserved continuation reaches the last pre-dispatch gate") { pending.current != nil }
        let saved = try #require(setup.host.server.state.agents.first { $0.id == setup.lead }?.orchestrator?[setup.work])
        #expect(saved.continuation != nil)

        let replacement = AgentID()
        try await setup.host.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == setup.lead })
            var lead = try #require(state.agents[index].orchestrator)
            let item = try #require(lead.work.firstIndex { $0.id == setup.work })
            lead.work[item].threadID = replacement
            state.agents[index].orchestrator = lead
        }
        try await release(pending, on: setup.host.server)
        await recovery.value
        await setup.host.server.orchestratorDesk?.continueInterrupted(after: 0)

        #expect(setup.worker.stdin("prompt").isEmpty, "A reservation for the old assignment cannot reach its worker after reassignment.")
        #expect(setup.host.server.state.agents.first { $0.id == setup.lead }?.orchestrator?[setup.work]?.threadID == replacement)
    }

    @Test func unchangedReservationDeliversOnceAsTheSuccessfulControl() async throws {
        let setup = try await setup()
        defer { setup.stop() }
        let pending = try await holdBeforePrompt(setup)
        let recovery = Task { await setup.host.server.orchestratorDesk?.continueInterrupted(after: 0) }
        try await eventually("control continuation reaches the last pre-dispatch gate") { pending.current != nil }
        try await release(pending, on: setup.host.server)
        await recovery.value
        _ = try await setup.worker.waitForStdin("prompt")
        await setup.host.server.orchestratorDesk?.continueInterrupted(after: 0)
        #expect(setup.worker.stdin("prompt").count == 1, "An unchanged reserved operation is delivered once and never replayed.")
    }

    @Test func stopAfterPeerAcknowledgementFencesTheFinalRPCDelivery() async throws {
        try StubPi.installAsEngine()
        let setup = try await setup(workerEngine: .pi)
        defer { setup.stop() }
        let server = setup.host.server
        let receiver = try ExtensionClient(path: setup.host.socketPath)
        defer { receiver.closeConnection() }
        try receiver.send(.helloAgent(agentID: setup.worker.agent.id))

        try await eventually("the extension peer to register") {
            await server.pushMessage(toAgent: setup.worker.agent.id, text: "register peer receiver")
        }
        guard case .message(let registrationID, "register peer receiver", .task) = try receiver.readReply() else {
            Issue.record("The extension did not register")
            return
        }
        try receiver.send(.peerMessageReceived(agentID: setup.worker.agent.id, deliveryID: registrationID))
        _ = try await setup.worker.snapshot("the registration prompt to settle") { @Sendable in
            !$0.running && $0.messages.contains(where: { message in
                message.blocks.contains(where: { $0.text == "register peer receiver" })
            })
        }
        let authorization = try #require(await MainActor.run { () -> (@Sendable () -> Bool)? in
            guard let desk = server.orchestratorDesk,
                  let permit = desk.deliveryFence.permit(for: setup.lead) else { return nil }
            return desk.deliveryFence.authorization(for: permit)
        })
        let controlText = "authorized W467 control"
        #expect(await server.pushMessage(toAgent: setup.worker.agent.id, text: controlText, wake: nil,
                                         authorizedBy: setup.lead, authorization: authorization))
        guard case .message(let controlID, let control, .task) = try receiver.readReply() else {
            Issue.record("The authorized control did not reach the peer")
            return
        }
        #expect(control == controlText)
        try receiver.send(.peerMessageReceived(agentID: setup.worker.agent.id, deliveryID: controlID))
        _ = try await setup.worker.snapshot("the authorized control to reach the RPC transcript") { @Sendable in
            !$0.running && $0.messages.contains(where: { message in
                message.blocks.contains(where: { $0.text == controlText })
            })
        }
        let promptCount = setup.worker.stdin("prompt").count

        let pending = try await holdBeforePrompt(setup)
        let staleText = "stale W467 continuation"
        #expect(await server.pushMessage(toAgent: setup.worker.agent.id, text: staleText, wake: nil,
                                         authorizedBy: setup.lead, authorization: authorization))
        guard case .message(let deliveryID, let text, .task) = try receiver.readReply(timeout: .seconds(10)) else {
            Issue.record("The authorized message did not reach the peer")
            return
        }
        #expect(text == staleText)
        try receiver.send(.peerMessageReceived(agentID: setup.worker.agent.id, deliveryID: deliveryID))
        try await eventually("the acknowledged message to reach its final RPC preflight") { pending.current != nil }

        try await server.stopOrchestrator(setup.lead)
        try await release(pending, on: server)

        #expect(setup.worker.stdin("prompt").count == promptCount, "Stop between peer acknowledgement and RPC delivery withholds the continuation.")
        let final = try await setup.worker.snapshot("the stopped worker to remain without the recovery prompt")
        #expect(!final.messages.contains(where: { message in
            message.blocks.contains(where: { $0.text.contains(staleText) })
        }))
    }

    @Test func stopAndResumeDiscardPermitFromBusyPeerQueueBeforeFreshInput() async throws {
        try StubPi.installAsEngine()
        let setup = try await setup(workerEngine: .pi)
        defer { setup.stop() }
        let server = setup.host.server
        let receiver = try ExtensionClient(path: setup.host.socketPath)
        defer { receiver.closeConnection() }
        try receiver.send(.helloAgent(agentID: setup.worker.agent.id))

        try await eventually("the extension peer to register") {
            await server.pushMessage(toAgent: setup.worker.agent.id, text: "register peer receiver")
        }
        guard case .message(let registrationID, "register peer receiver", .task) = try receiver.readReply() else {
            Issue.record("The extension did not register")
            return
        }
        try receiver.send(.peerMessageReceived(agentID: setup.worker.agent.id, deliveryID: registrationID))
        _ = try await setup.worker.snapshot("the registration prompt to settle") { @Sendable in
            !$0.running && $0.messages.contains(where: { message in
                message.blocks.contains(where: { $0.text == "register peer receiver" })
            })
        }

        let before = try await setup.worker.snapshot()
        let runID = UUID()
        #expect(try await setup.worker.send("tools:0 hold-settle", operationID: runID, from: before) == .accepted(operationID: runID))
        _ = try await setup.worker.snapshot("the first turn to hold before settle") { @Sendable in
            $0.running && $0.provisional.contains { $0.role == "assistant" && $0.status == "stop" }
        }

        let authorization = try #require(await MainActor.run { () -> (@Sendable () -> Bool)? in
            guard let desk = server.orchestratorDesk,
                  let permit = desk.deliveryFence.permit(for: setup.lead) else { return nil }
            return desk.deliveryFence.authorization(for: permit)
        })
        let staleText = "stale W467 continuation"
        #expect(await server.pushMessage(toAgent: setup.worker.agent.id, text: staleText, wake: nil,
                                         authorizedBy: setup.lead, authorization: authorization))
        guard case .message(let deliveryID, let text, .task) = try receiver.readReply() else {
            Issue.record("The authorized continuation did not reach the peer")
            return
        }
        #expect(text == staleText)
        try receiver.send(.peerMessageReceived(agentID: setup.worker.agent.id, deliveryID: deliveryID))
        _ = try await setup.worker.snapshot("the received continuation to enter the busy queue") { @Sendable in
            $0.queue?.items.contains { $0.text == staleText } == true
        }

        try await server.stopOrchestrator(setup.lead)
        try await server.resumeOrchestrator(setup.lead)
        setup.worker.releaseSettle()
        _ = try await setup.worker.snapshot("Stop to settle the busy worker", timeout: .seconds(30)) { @Sendable in !$0.running }
        let afterStop = try #require(try await setup.worker.request(.snapshot()).snapshotValue)
        _ = try await setup.worker.send("fresh-after-resume", from: afterStop)
        let final = try await setup.worker.snapshot("fresh input to finish and discard stale authority", timeout: .seconds(30)) { @Sendable in
            !$0.running && $0.messages.contains(where: { message in
                message.blocks.contains(where: { $0.text.contains("fresh-after-resume") })
            }) && $0.queue?.items.contains { $0.text == staleText } != true
        }
        #expect(!final.messages.contains(where: { message in
            message.blocks.contains(where: { $0.text.contains(staleText) })
        }))
    }
}
