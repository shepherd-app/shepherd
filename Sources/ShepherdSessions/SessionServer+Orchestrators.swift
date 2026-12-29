import Foundation
import ShepherdCore
import ShepherdProtocol

/// Evidence captured with one exact `.done` status on the server queue. The assistant text itself never leaves the
/// thread state; only the classification needed by Orchestrator work and the completion identity are carried onward.
struct OrchestratorTurnCompletion: Sendable {
    let turnSequence: Int?
    let completedAt: Double?
    let failure: TurnFailure?
    let quotaExhaustion: Bool
    /// Exact successful reply from this settled turn. Omitted for failures and quota notices.
    let assistantText: String?
}

// An Orchestrator is an ordinary thread whose record says so (`Agent.orchestrator`). What it dispatches is `OrchestratorDesk`'s.
extension SessionServer {
    /// Called once, before accepting settings requests: whether this host starts with Orchestrators on. Later changes go through its
    /// settings request. A host that still has Projects never offers them.
    public func configureOrchestrators(enabled: Bool) {
        queue.async {
            guard self.retiresLogicalProjects, self.orchestratorsEnabled == nil else { return }
            self.orchestratorsEnabled = enabled
        }
    }

    /// Dispatches for this host's Orchestrators from here on. Once, after its threads and pull request links are served, so work a
    /// restart cut short goes on.
    @MainActor
    /// `tookOver`: this host became a new build in place, so threads an earlier one started still run.
    func serveOrchestrators(_ hosting: ThreadHosting, tookOver: Bool = false) {
        guard orchestratorDesk == nil else { return }
        orchestratorDesk = OrchestratorDesk(server: self, hosting: hosting, tookOver: tookOver)
    }

    /// Makes a thread an Orchestrator, or an ordinary thread again. Its tools come with its next start, so this is for a thread being made.
    public func setOrchestrator(_ agentID: AgentID, _ on: Bool) async throws {
        try await mutateStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == agentID }) else { throw SessionServerError.noSuchAgent(agentID) }
            // Its record holds the work list: turning on what is already on must not empty it.
            if on { state.agents[index].orchestrator = state.agents[index].orchestrator ?? OrchestratorLead() } else { state.agents[index].orchestrator = nil }
        }
    }

    /// The person's Stop and Resume for everything an Orchestrator dispatched.
    @MainActor
    public func stopOrchestrator(_ agentID: AgentID) async throws { try await desk().stop(agentID) }
    @MainActor
    public func resumeOrchestrator(_ agentID: AgentID) async throws { try await desk().resume(agentID) }
    /// The person's Clear Past Work for an Orchestrator's settled history.
    @MainActor
    public func clearOrchestratorPastWork(_ agentID: AgentID) async throws { try await desk().clearPastWork(agentID) }

    @MainActor
    private func desk() throws -> OrchestratorDesk {
        guard let orchestratorDesk else { throw OrchestratorRefusal("Orchestrators are unavailable on this host.") }
        return orchestratorDesk
    }

    /// A tool call from an Orchestrator's own thread. `agent` is who the connection belongs to, already checked.
    func orchestratorCall(_ request: OrchestratorCall, from agent: AgentID, completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        Task { @MainActor in
            do { completion(.success(try await self.desk().perform(request, from: agent))) } catch { completion(.failure(error)) }
        }
    }

    // MARK: What the desk asks of threads

    var drainsForUpdate: Bool { queue.sync { drainingForUpdate } }

    /// The thread's last message, as its own words.
    func lastAssistantText(_ agentID: AgentID) -> String? {
        queue.sync {
            guard let thread = rpcThread(forAgent: agentID) else { return nil }
            let last = thread.live.last { $0.value.role == "assistant" }?.value ?? thread.history.last { $0.role == "assistant" }
            return last?.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n")
        }
    }

    func currentTurnSequence(_ agentID: AgentID) async -> Int? {
        await enqueueValue { self.rpcThread(forAgent: agentID)?.turnSequence }
    }

    /// The live setting, after the thread has accepted a model change. Pi keeps it on its RPC
    /// thread; other harnesses also persist it to the agent record from `onSettingChanged`.
    func currentThreadModel(_ agentID: AgentID) async -> String? {
        await enqueueValue { self.currentThreadModelOnQueue(agentID) }
    }

    /// Server-queue form for authorization that runs at peer receipt or actual dispatch.
    func currentThreadModelOnQueue(_ agentID: AgentID) -> String? {
        guard let agent = store.state.agents.first(where: { $0.id == agentID }) else { return nil }
        let model = agent.runsOnPi ? rpcThread(forAgent: agentID)?.model : agent.model
        guard let model, !model.isEmpty else { return nil }
        return (agent.engine ?? .pi).qualified(model)
    }

    /// Server-queue form for a state mutation that must fence its effect in the same queue turn.
    func currentTurnSequenceOnQueue(_ agentID: AgentID) -> Int? {
        rpcThread(forAgent: agentID)?.turnSequence
    }

    func stopThread(_ agentID: AgentID) {
        queue.async { self.rpcThread(forAgent: agentID)?.stop { _ in } }
    }

    /// Moves a resting thread to `model`, keeping its conversation. Its failed turn can't be retried there: pi's checkpoint holds
    /// only for the model it was made on.
    func setThreadModel(_ agentID: AgentID, to model: String, expectedTurnSequence: Int? = nil,
                        authorization: @escaping @Sendable () -> Bool = { true }) async throws {
        guard case .snapshot(let now) = try await nativeThread(agentID: agentID, request: .snapshot()) else {
            throw OrchestratorRefusal("The thread could not be read.")
        }
        if let expectedTurnSequence, await currentTurnSequence(agentID) != expectedTurnSequence {
            throw OrchestratorRefusal("The work changed before its model could be switched.")
        }
        guard authorization() else { throw OrchestratorRefusal("The work changed before its model could be switched.") }
        // Orchestrator models use the offered catalog (bare means Pi), whereas a native bare pick stays on the thread's harness.
        let picked = AgentEngine.parse(model)
        if case .failure(_, let message) = try await nativeThreadAuthorized(agentID: agentID, request: .setModel(
            expectedSessionID: now.piSessionID, generation: now.generation, operationID: UUID(),
            model: picked.engine.rawValue + ":" + picked.model), expectedTurnSequence: expectedTurnSequence,
            authorization: authorization) {
            throw OrchestratorRefusal(message)
        }
    }
}
