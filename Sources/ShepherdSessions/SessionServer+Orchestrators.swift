import Foundation
import ShepherdCore
import ShepherdProtocol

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

    func stopThread(_ agentID: AgentID) {
        queue.async {
            guard let thread = self.rpcThread(forAgent: agentID) else { return }
            if let opening = thread.startup?.openingID { thread.withdrawOpeningPrompt(id: opening) }
            thread.stop { _ in }
        }
    }

    /// Live identity confirmed right after `setThreadModel` settles; continuation delivery
    /// must still match every field before sending to the worker.
    struct ConfirmedThreadModel: Sendable, Equatable {
        let sessionID: SessionID
        let piSessionID: String?
        let generation: String
        let engine: AgentEngine
        let model: String
    }

    /// Returned when a thread model change fails or rolls back after attempting a harness move.
    struct ThreadModelChangeFailure: Error, Sendable {
        let message: String
        let sessionAfterMove: SessionID?
        let attemptedMove: Bool
    }

    enum BoundContinuationResult: Sendable, Equatable {
        case delivered
        case mismatched
        case failed
    }

    /// Moves a resting thread to `model`, keeping its conversation. Its failed turn can't be retried there: pi's checkpoint holds
    /// only for the model it was made on.
    func setThreadModel(_ agentID: AgentID, to model: String,
                        authorized: @escaping @Sendable (ShepherdState) -> Bool) async throws -> ConfirmedThreadModel {
        let target = AgentEngine.parse(model)
        guard case .snapshot(let now) = try await nativeThread(agentID: agentID, request: .snapshot()),
              !now.running else { throw OrchestratorRefusal("The thread is not resting.") }
        // A native pick may itself replace the process. Only accept a new
        // generation for a pick which actually requires a harness move.
        let preflight = try await enqueue { [self] () -> (session: SessionID, piSessionID: String?, moves: Bool) in
            guard !movingThreads.contains(agentID), harnessSwitches[agentID] == nil,
                  let bound = boundSession(of: agentID),
                  let thread = rpcThread(forAgent: agentID), thread.session.id == bound,
                  thread.generation == now.generation, (thread.piSessionID ?? "") == now.piSessionID,
                  !thread.running, thread.session.isAlive, thread.isServable, authorized(store.state) else {
                throw OrchestratorRefusal("This turn no longer owns the fallback.")
            }
            let engine = store.state.agents.first { $0.id == agentID }?.engine ?? .pi
            let moves = engine != target.engine || (engine != .pi && harnesses[engine]?.relaunches(from: thread.model, to: target.model) == true)
            return (bound, thread.piSessionID, moves)
        }
        // Orchestrator models use the offered catalog (bare means Pi), whereas a native bare pick stays on the thread's harness.
        let qualified = target.engine.rawValue + ":" + target.model
        let result: NativeThreadResult
        do {
            result = try await nativeThread(agentID: agentID, request: .setModel(
                expectedSessionID: now.piSessionID, generation: now.generation, operationID: UUID(), model: qualified))
        } catch {
            let after = await enqueueValue { [self] in boundSession(of: agentID) }
            throw ThreadModelChangeFailure(message: "The fallback model could not be applied.",
                                           sessionAfterMove: after, attemptedMove: preflight.moves)
        }
        guard case .accepted = result else {
            let after = await enqueueValue { [self] in boundSession(of: agentID) }
            let message: String
            if case .failure(_, let detail) = result { message = detail } else { message = "The fallback model was refused." }
            throw ThreadModelChangeFailure(message: message,
                                           sessionAfterMove: after, attemptedMove: preflight.moves)
        }
        return try await enqueue { [self] in
            guard !movingThreads.contains(agentID), harnessSwitches[agentID] == nil,
                  let bound = boundSession(of: agentID),
                  let thread = rpcThread(forAgent: agentID), thread.session.id == bound,
                  thread.session.isAlive, thread.isServable, !thread.running,
                  preflight.moves || (bound == preflight.session && thread.generation == now.generation && thread.piSessionID == preflight.piSessionID),
                  thread.model == target.model,
                  (store.state.agents.first { $0.id == agentID }?.engine ?? .pi) == target.engine else {
                throw ThreadModelChangeFailure(message: "The fallback model was not confirmed.",
                                               sessionAfterMove: boundSession(of: agentID), attemptedMove: preflight.moves)
            }
            return ConfirmedThreadModel(sessionID: bound, piSessionID: thread.piSessionID,
                                        generation: thread.generation, engine: target.engine, model: target.model)
        }
    }
}
