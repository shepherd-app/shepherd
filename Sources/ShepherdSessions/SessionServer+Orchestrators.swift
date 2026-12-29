import Foundation
import ShepherdCore
import ShepherdProtocol

/// Evidence captured with one exact `.done` status on the server queue. The assistant text itself never leaves the
/// thread state; only the classification needed by Orchestrator work and the completion identity are carried onward.
struct OrchestratorRPCIdentity: Equatable, Sendable {
    let lifetime: String
    let turnSequence: Int
    let completedAt: Double?
    let running: Bool

    func namesSameTurn(as other: Self) -> Bool {
        lifetime == other.lifetime && turnSequence == other.turnSequence && completedAt == other.completedAt
    }
}

struct OrchestratorTurnCompletionKey: Hashable, Sendable {
    let rpcLifetime: String?
    let sequence: Int?
    let completedAt: Double?

    func follows(_ previous: Self) -> Bool {
        guard rpcLifetime == previous.rpcLifetime else { return rpcLifetime != nil }
        if let sequence {
            if let previousSequence = previous.sequence { return sequence > previousSequence }
            if let previousStamp = previous.completedAt, let stamp = completedAt { return stamp >= previousStamp }
            return true
        }
        guard previous.sequence == nil else { return false }
        if let previousStamp = previous.completedAt, let stamp = completedAt { return stamp > previousStamp }
        return self != previous
    }
}

struct OrchestratorTurnCompletion: Sendable {
    let rpcLifetime: String?
    let turnSequence: Int?
    let completedAt: Double?
    let failure: TurnFailure?
    let quotaExhaustion: Bool
    /// Exact successful reply from this settled turn. Omitted for failures and quota notices.
    let assistantText: String?

    init(rpcLifetime: String? = nil, turnSequence: Int?, completedAt: Double?, failure: TurnFailure?,
         quotaExhaustion: Bool, assistantText: String?) {
        self.rpcLifetime = rpcLifetime
        self.turnSequence = turnSequence
        self.completedAt = completedAt
        self.failure = failure
        self.quotaExhaustion = quotaExhaustion
        self.assistantText = assistantText
    }

    func matches(_ live: OrchestratorRPCIdentity?) -> Bool {
        if let rpcLifetime {
            guard let live, live.lifetime == rpcLifetime else { return false }
        }
        if let turnSequence, live?.turnSequence != turnSequence { return false }
        return true
    }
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

    /// A history lookup must never attach a session. Read the whole saved branch off
    /// the server queue so even receipts outside the most recent page can be proven.
    @MainActor
    func retirementReports(for agent: Agent) async -> [NativeThreadMessage] {
        let session = agent.effectivePiSessionID
        if let loaded: [NativeThreadMessage] = await enqueueValue({
            guard let thread = self.rpcThread(forAgent: agent.id), thread.piSessionID == session,
                  !thread.historyUnread else { return nil }
            return thread.history.filter { $0.workReportBatch != nil }
                + thread.live.compactMap { $0.value.workReportBatch == nil ? nil : $0.value }
        }) { return loaded }
        guard let tab = state.tabs.first(where: { $0.id == agent.tabID }),
              let pane = agent.paneID, let leaf = tab.layout.leaf(withID: pane) else { return [] }
        let cwd = (leaf.cwd as NSString).expandingTildeInPath
        let root = pi.sessionsRoot, origins = originStore
        let harness = agent.engine.flatMap { harnesses[$0] }
        return await Task.detached(priority: .utility) {
            let file = if let harness { harness.transcript(sessionID: session, cwd: cwd) }
                else { PiSessionFile.file(sessionID: session, cwd: cwd, sessionsRoot: root) }
            guard let file, let data = FileManager.default.contents(atPath: file.path) else { return [NativeThreadMessage]() }
            let messages = harness == nil ? PiSessionFile.branchMessages(data) : KestrelSessionFile.messages(data)
            let records = Dictionary(origins.loadSession(sessionID: session).entries.map { ($0.id, $0.record) },
                                     uniquingKeysWith: { $1 })
            var rows = RPCThreadState.shownHistory(messages).compactMap { id, message -> NativeThreadMessage? in
                guard message.role == "user" else { return nil }
                var row = NativeThreadMessage(entryID: id, role: "user", blocks: message.texts.map { .init(kind: .text, text: $0) })
                row.timestamp = message.timestamp
                row.restoreDelivery(operation: records[id]?.operationID, batch: records[id]?.workReportBatch)
                return row
            }
            origins.reports(session).restore(in: &rows)
            return rows.filter { $0.workReportBatch != nil }
        }.value
    }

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

    func currentOrchestratorRPCIdentity(_ agentID: AgentID) async -> OrchestratorRPCIdentity? {
        await enqueueValue { self.currentOrchestratorRPCIdentityOnQueue(agentID) }
    }

    /// Server-queue identity for an exact completion or a safe continuation fence.
    func currentOrchestratorRPCIdentityOnQueue(_ agentID: AgentID) -> OrchestratorRPCIdentity? {
        guard let thread = rpcThread(forAgent: agentID) else { return nil }
        let completedAt = store.state.agents.first { $0.id == agentID }?.completedAt
        return OrchestratorRPCIdentity(lifetime: thread.generation, turnSequence: thread.turnSequence,
                                       completedAt: completedAt, running: thread.running)
    }

    /// The live setting, after the thread has accepted a model change. Pi keeps it on its RPC
    /// thread; other harnesses also persist it to the agent record from `onSettingChanged`.
    func currentThreadModel(_ agentID: AgentID) async -> String? {
        await enqueueValue {
            self.currentThreadModelOnQueue(agentID)
        }
    }

    /// Server queue: model evidence for a delivery or fallback guard that must run beside dispatch admission.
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
