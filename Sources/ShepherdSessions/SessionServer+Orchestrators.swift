import Foundation
import ShepherdCore
import ShepherdProtocol

extension SessionServer {
    static let stopOrchestratorsFirst = "Stop active Orchestrator work before turning this off."

    /// Called once, before accepting settings requests. Subsequent changes must go
    /// through the same authenticated admission check on every client.
    public func configureOrchestrators(enabled: Bool) {
        queue.async {
            guard let runtime = self.orchestratorRuntime, runtime.enabled == nil else { return }
            runtime.enabled = enabled
        }
    }

    func orchestratorRequest(_ request: OrchestratorRequest, completion: @escaping @Sendable (Result<OrchestratorResult, Error>) -> Void) {
        guard let runtime = orchestratorRuntime, runtime.enabled == true, !runtime.changingExperiment else {
            completion(.failure(OrchestrationError("Orchestrators are unavailable on this host."))); return
        }
        switch request {
        case .message, .compose, .resume, .schedule:
            guard !drainingForUpdate else { completion(.failure(OrchestrationError("The host is updating."))); return }
            runtime.refreshCatalog()
        default: break
        }
        if case .compose = request {
            // A model, level, speed or picture is checked against the catalog: wait for the first one rather than refuse.
            runtime.whenCatalogReady { [weak self, weak runtime] in
                // The experiment may have been disabled while the first catalog loaded.
                guard let self, let runtime, self.orchestratorRuntime === runtime, !runtime.closed,
                      runtime.enabled == true, !runtime.changingExperiment, !self.drainingForUpdate else {
                    completion(.failure(OrchestrationError("Orchestrators are unavailable on this host.")))
                    return
                }
                runtime.perform({ try $0.request(request) }, completion: completion)
            }
            return
        }
        runtime.perform({ try $0.request(request) }, completion: completion)
    }

    func orchestratorTool(_ request: OrchestratorTool, agent: AgentID, client: ExtensionConnection,
                          completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        guard let runtime = orchestratorRuntime, runtime.agents.contains(agent), !drainingForUpdate else {
            completion(.failure(OrchestrationError("The agent is no longer running."))); return
        }
        if case .direct(let operation, let space, let action) = request {
            guard client.directCall == nil, runtime.enabled == true, !runtime.changingExperiment else {
                completion(.failure(OrchestrationError("Direct tools are unavailable."))); return
            }
            let call = OrchestratorDirect(agent: agent, operation: operation, spaceID: space, action: action)
            client.directCall = call
            runtime.runDirect(call, spaces: store.state.spaces, home: pi.files) { result in
                client.directCall = nil
                completion(result)
            }
            return
        }
        let spaces = store.state.spaces.filter { !$0.hidden }
        runtime.perform({ try $0.tool(request, agent: agent, spaces: spaces) }, completion: completion)
    }
}

/// Lives for one server start. No session is published in the ordinary Agent, peer or Fleet lists.
final class OrchestratorRuntime: @unchecked Sendable {
    private weak var server: SessionServer?
    private let queue: DispatchQueue
    private let directory: URL
    let runner: OrchestratorRunner
    var enabled: Bool?
    var changingExperiment = false
    private(set) var agents = Set<AgentID>()
    private var directCalls: [AgentID: OrchestratorDirect] = [:]
    private var pending = 0
    private var refreshing = false
    private var catalogReady = false
    private var catalogWaiters: [() -> Void] = []
    private(set) var closed = false
    private var preparing = Set<AgentID>()
    private var creating = [AgentID: Task<Void, Never>]()
    private var pressureTask: Task<Void, Never>?
    var busy: Bool { !agents.isEmpty || !directCalls.isEmpty || pending > 0 || !catalogWaiters.isEmpty }

    private var invalidating = false
    private lazy var owner = OrchestratorOwner(directory: directory, changed: { [weak self] stream in
        self?.queue.async { [weak self] in self?.changed(stream) }
    }) { [weak self] effect in
        self?.queue.async { [weak self] in self?.apply(effect) }
    }

    private func changed(_ stream: OrchestratorStream?) {
        guard !closed else { return }
        if let stream { server?.orchestratorsChanged(stream); return }
        guard !invalidating else { return }
        invalidating = true
        queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
            guard let self, !self.closed else { return }
            self.invalidating = false
            self.server?.orchestratorsChanged(nil)
        }
    }

    init(server: SessionServer) {
        self.server = server
        queue = server.queue
        directory = server.store.url.deletingLastPathComponent().appendingPathComponent("orchestrators", isDirectory: true)
        runner = OrchestratorRunner(queue: server.queue, setup: server.pi, socket: server.socketPath)
        runner.assistantText = { [weak self] agent, text, intermediate in
            guard let self, !self.closed else { return }
            let owner = self.owner
            owner.queue.async { owner.assistantText(agent, text: text, intermediate: intermediate) }
        }
        runner.activity = { [weak self] agent, kind, detail in
            guard let self, !self.closed else { return }
            let owner = self.owner
            owner.queue.async { owner.recordActivity(agent, kind: kind, detail: detail) }
        }
        runner.observedModel = { [weak self] agent, actual in
            guard let self, !self.closed else { return }
            let owner = self.owner
            owner.queue.async { owner.observe(agent, model: actual) }
        }
    }

    func agent(for pid: pid_t) -> AgentID? { agents.first { runner.owns($0, pid: pid) } }

    func perform<T: Sendable>(_ work: @escaping @Sendable (OrchestratorOwner) throws -> T,
                              completion: @escaping @Sendable (Result<T, Error>) -> Void) {
        pending += 1
        let owner = owner
        owner.queue.async {
            let result = Result { try work(owner) }
            self.queue.async {
                self.pending -= 1
                completion(self.closed ? .failure(OrchestrationError("The host stopped.")) : result)
            }
        }
    }

    func cancelDirectCalls() {
        for call in directCalls.values { call.cancel() }
    }

    func runDirect(_ call: OrchestratorDirect, spaces: [Space], home: PiHome,
                   completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        guard !closed, directCalls[call.agent] == nil else {
            completion(.failure(OrchestrationError("Use one direct tool at a time."))); return
        }
        directCalls[call.agent] = call
        perform({ try $0.reserveDirect(call, spaces: spaces, home: home) }) { [self] result in
            switch result {
            case .failure(let error):
                directCalls[call.agent] = nil
                completion(.failure(error))
            case .success(let scope):
                guard let server, !server.drainingForUpdate, agents.contains(call.agent),
                      server.store.state.spaces == spaces else {
                    call.cancel()
                    finishDirect(call, completion) { throw CancellationError() }
                    return
                }
                if call.mutation != nil {
                    // Commit this one bounded local file on the owner's lane, serialized with Stop.
                    finishDirect(call, completion) { try scope.run(call.action, cancelled: { call.cancelled }) }
                } else {
                    call.start(in: scope) { result in
                        self.queue.async { self.finishDirect(call, completion) { try result.get() } }
                    }
                }
            }
        }
    }

    private func finishDirect(_ call: OrchestratorDirect, _ completion: @escaping @Sendable (Result<String, Error>) -> Void,
                              operation: @escaping @Sendable () throws -> String) {
        perform({ try $0.completeDirect(call, operation: operation) }) { [self] outcome in
            directCalls[call.agent] = nil
            completion(outcome)
        }
    }

    /// Runs `proceed` on the server queue once the owner has been given a model catalog. Server queue.
    func whenCatalogReady(_ proceed: @escaping () -> Void) {
        if catalogReady || closed { proceed(); return }
        catalogWaiters.append(proceed)
        refreshCatalog()
    }

    private func catalogLoaded() {
        catalogReady = true
        let waiting = catalogWaiters
        catalogWaiters = []
        for proceed in waiting { proceed() }
    }

    func refreshCatalog() {
        guard let server, !refreshing else { return }
        refreshing = true
        let owner = owner
        DispatchQueue.global(qos: .userInitiated).async {
            let listing = server.modelListing()
            self.queue.async {
                self.refreshing = false
                guard !self.closed else { return }
                owner.queue.async {
                    owner.setModels(listing)
                    owner.inspectInterruptedWriters()
                    self.queue.async { self.catalogLoaded() }
                }
            }
        }
    }

    private func samplePressure() {
        guard !closed, pressureTask == nil, !agents.isEmpty else { return }
        let count = agents.count
        let owner = owner
        pressureTask = Task { [weak self] in
            let sample = await FleetPressureSampler().sample(activeAgents: count)
            guard !Task.isCancelled else { return }
            owner.queue.async { owner.setPressure(sample) }
            self?.queue.asyncAfter(deadline: .now() + 15) { [weak self] in
                self?.pressureTask = nil
                self?.samplePressure()
            }
        }
    }

    private func apply(_ effect: OrchestratorOwner.Effect) {
        guard !closed, let server else { return }
        switch effect {
        case .stop(let agent):
            if let creation = creating[agent] {
                // BoundedCommand reaps the entire Git process group before releasing the reservation.
                creation.cancel()
            } else if preparing.remove(agent) != nil {
                finished(agent, .failure(OrchestratorTurnFailure.stopped))
            } else { runner.stop(agent) }
        case .launch(let launch):
            let turn = launch.turn
            agents.insert(turn.agent)
            preparing.insert(turn.agent)
            samplePressure()
            if let isolation = launch.isolation {
                guard server.store.state.spaces.contains(where: { !$0.hidden && $0.id == launch.space && $0.path == isolation.source }) else {
                    preparing.remove(turn.agent)
                    finished(turn.agent, .failure(OrchestrationError("Space moved or disappeared before checkout.")))
                    return
                }
                creating[turn.agent] = Task.detached(priority: .userInitiated) {
                    let result = Result { try isolation.prepare() }
                    self.queue.async {
                        guard !self.closed, let creation = self.creating.removeValue(forKey: turn.agent) else { return }
                        if creation.isCancelled {
                            self.preparing.remove(turn.agent)
                            self.finished(turn.agent, .failure(OrchestratorTurnFailure.stopped))
                            return
                        }
                        self.perform({ try $0.pin(result.get(), for: launch) }) { pinned in
                            guard !self.closed, self.preparing.contains(turn.agent) else { return }
                            switch pinned {
                            case .success(let ready): self.start(ready, server: server)
                            case .failure(let error):
                                self.preparing.remove(turn.agent)
                                self.finished(turn.agent, .failure(error))
                            }
                        }
                    }
                }
            } else { start(launch, server: server) }
        }
    }

    private func start(_ launch: OrchestratorOwner.Launch, server: SessionServer) {
        let turn = launch.turn
        // A stop can arrive while the home is being prepared. It invalidates the reservation
        // immediately on this queue, before the process gets any prompt.
        DispatchQueue.global(qos: .userInitiated).async {
            let issue = server.pi.prepare()
            let links = Result { if launch.space != nil { try OrchestratorWriteScope.checkLinks(in: turn.folder) } }
            self.queue.async {
                guard !self.closed, self.preparing.remove(turn.agent) != nil else { return }
                do {
                    if let issue { throw OrchestrationError(issue.description) }
                    guard !server.drainingForUpdate else { throw OrchestrationError("Host is updating.") }
                    if let space = launch.space {
                        let source = launch.isolation?.source ?? turn.folder
                        guard server.store.state.spaces.contains(where: { !$0.hidden && $0.id == space && $0.path == source }) else {
                            throw OrchestrationError("Space moved or disappeared before launch.")
                        }
                    }
                    try links.get()
                    let directory = try launch.openDirectory()
                    defer { if let directory { close(directory) } }
                    let cwd = turn.folder
                    try self.runner.start(agent: turn.agent, session: turn.session, cwd: cwd, model: turn.model, thinking: turn.thinking,
                                          serviceTier: turn.serviceTier, reassert: launch.reassert, images: launch.images,
                                          lead: launch.space == nil, readOnly: launch.readOnly, prompt: launch.prompt, processMarker: launch.marker,
                                          exitReceipt: launch.exitReceipt, directoryFD: directory) { [weak self] result in
                        self?.completed(launch, result: result)
                    }
                } catch { self.finished(turn.agent, .failure(error)) }
            }
        }
    }

    private func completed(_ launch: OrchestratorOwner.Launch, result: Result<String, Error>) {
        let agent = launch.turn.agent
        guard let isolation = launch.isolation else { finished(agent, result); return }
        DispatchQueue.global(qos: .utility).async {
            let review = isolation.review()
            self.queue.async { self.finished(agent, result, isolationReview: review) }
        }
    }

    private func finished(_ agent: AgentID, _ result: Result<String, Error>, isolationReview: OrchestratorIsolation.Review? = nil) {
        guard !closed, agents.remove(agent) != nil else { return }
        directCalls[agent]?.cancel()
        perform({ $0.finish(agent, result: result, isolationReview: isolationReview) }, completion: { _ in })
    }

    func shutdown(reapDeadline: DispatchTime) {
        closed = true
        cancelDirectCalls()
        catalogLoaded()   // wake pending sends so they can report the shutdown
        pressureTask?.cancel()
        for task in creating.values { task.cancel() }
        creating.removeAll()
        preparing.removeAll()
        runner.shutdown(reapDeadline: reapDeadline)
    }
}
