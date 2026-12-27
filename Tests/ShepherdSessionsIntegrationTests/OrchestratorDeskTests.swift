import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// An Orchestrator's work on real threads, a stub pi and a scratch repository: started at once on branches of their own, told
/// back to the lead, closed by a merge, moved off a limited provider, and stopped.
@Suite("Orchestrator desk", .mainActorExclusive)
@MainActor
struct OrchestratorDeskTests {
    @MainActor final class Setup {
        var h: ScratchServer
        let root: URL
        let repo: URL
        let lead = AgentID()
        let mail: ExtensionClient
        /// Read from the server, never held: a desk the host let go of must not go on hearing threads.
        var desk: OrchestratorDesk { h.server.orchestratorDesk! }
        let hosting: ThreadHosting
        private var reporters: [Int: ExtensionClient] = [:]

        init(environment: [String: String] = [:], seed: (inout OrchestratorLead, SpaceID) throws -> Void = { _, _ in }) async throws {
            try StubPi.installAsEngine()
            let dir = try makeScratchDirectory("desk")
            let pi = PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path)
            h = try ScratchServer(dir: dir, pi: pi)
            root = try makeScratchDirectory("orch")
            repo = root.appendingPathComponent("shop")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            try "# shop\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Shepherd Tests"], ["config", "user.email", "tests@example.com"],
                         ["add", "."], ["commit", "-qm", "initial"]] { _ = try git(args, in: repo) }
            let hosting = ThreadHosting(defaults: {
                ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head,
                                       worktreeFetchBeforeCreate: false)
            }, launch: {
                var settings = AgentLaunchSettings()
                settings.childEnvironment = environment
                return settings
            }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
            self.hosting = hosting
            h.server.serveThreads(hosting)
            let space = Space(name: "Shop", path: repo.path)
            try await h.server.addSpace(space)
            let pane = LeafPane(cwd: repo.path, agentID: lead)
            let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            var agent = Agent(id: lead, name: "Shop work", spaceID: space.id, tabID: tab.id, paneID: pane.id)
            var initial = OrchestratorLead()
            try seed(&initial, space.id)
            agent.orchestrator = initial
            try await h.server.addAgent(agent, withTab: tab)
            mail = try ExtensionClient(path: h.socketPath)
            try mail.send(.helloAgent(agentID: lead))
            h.server.serveOrchestrators(hosting)
            _ = try #require(h.server.orchestratorDesk)
        }

        /// The host becomes a new build in place: `meanwhile` happens with no desk there to see it.
        func updateHost(tookOver: Bool = true, _ meanwhile: () async throws -> Void) async throws {
            weak var last = h.server.orchestratorDesk
            h.server.orchestratorDesk = nil
            try await eventuallyOnMain("the last build's desk to be gone") { last == nil }
            try await meanwhile()
            h.server.serveOrchestrators(hosting, tookOver: tookOver)
        }

        /// The next message to the lead that says `words`.
        func news(_ words: String) async throws -> String {
            let client = Unchecked(value: mail)
            while true {
                if case .message(_, let text, _) = try await blocking({ try client.value.readReply(timeout: .seconds(30)) }), text.contains(words) { return text }
            }
        }

        /// The stub pi loads no extensions, so what a worker's status extension reports as its turn starts and ends is said here.
        func runs(_ work: Int) async throws {
            try await eventuallyOnMain("W\(work)'s thread to start", timeout: .seconds(60)) {
                if let item = self.record[work], item.state == .failed { throw OrchestratorRefusal("W\(work) failed: \(item.detail)") }
                guard let id = self.record[work]?.threadID else { return false }
                return self.h.server.queue.sync { self.h.server.rpcThread(forAgent: id) != nil }
            }
            let id = try #require(record[work]?.threadID)
            if reporters[work] == nil { reporters[work] = try ExtensionClient(path: h.socketPath) }
            try reporters[work]?.send(.setAgentStatus(agentID: id, status: .working))
            try await eventuallyOnMain("W\(work) to work", timeout: .seconds(30)) { self.thread(work)?.status == .working }
        }

        /// Its turn starts, and ends once the stub has answered or failed.
        func finishes(_ work: Int) async throws {
            try await runs(work)
            let id = try #require(record[work]?.threadID)
            try await eventuallyOnMain("W\(work)'s turn to end", timeout: .seconds(30)) {
                // Not the reply every stub conversation opens with: that one is there before the turn begins.
                self.h.server.lastAssistantText(id).map { $0 != "Hello! How can I help?" } == true
                    && self.h.server.queue.sync { self.h.server.rpcThread(forAgent: id)?.running == false }
            }
            try reporters[work]?.send(.setAgentStatus(agentID: id, status: .done))
        }

        func restart() throws {
            reporters.values.forEach { $0.closeConnection() }
            reporters.removeAll()
            let dir = h.dir, pi = h.server.pi
            h.stop(keepFiles: true)
            h = try ScratchServer(dir: dir, pi: pi)
            h.server.serveThreads(hosting)
            h.server.serveOrchestrators(hosting)
        }

        func stop() {
            reporters.values.forEach { $0.closeConnection() }
            mail.closeConnection()
            h.stop()
            try? FileManager.default.removeItem(at: root)
        }

        var record: OrchestratorLead { h.server.state.agents.first { $0.id == lead }?.orchestrator ?? OrchestratorLead() }
        func thread(_ work: Int) -> Agent? { record[work]?.threadID.flatMap { id in h.server.state.agents.first { $0.id == id } } }

        @discardableResult
        func dispatch(_ work: OrchestratorCall.Dispatch...) async throws -> String { try await desk.perform(.dispatch(work: work), from: lead) }

        func settled(_ work: Int, _ state: OrchestratorWork.State) async throws {
            do {
                try await eventuallyOnMain("W\(work) to be \(state)", timeout: .seconds(30)) { self.record[work]?.state == state }
            } catch {
                Issue.record("W\(work) is \(String(describing: record[work]))")
                throw error
            }
        }
    }

    private struct ReviewHarness: AgentHarness {
        let id = AgentEngine.kestrel
        let name = "Review harness"
        let note = "Scratch"
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func models() -> ModelListing {
            ModelListing(models: ["scratch/reviewer", "stub/model-a"], defaultModel: nil, withoutThinking: ["scratch/reviewer"])
        }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            SessionCommand(argv: StubPi.command, env: [:])
        }
    }

    private struct FallbackTestHarness: AgentHarness {
        let id = AgentEngine.kestrel
        let name = "Fallback test harness"
        let note = "Scratch"
        let offeredModel: String
        let env: [String: String]
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func models() -> ModelListing {
            ModelListing(models: [offeredModel], defaultModel: nil)
        }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            SessionCommand(argv: StubPi.command, env: env)
        }
    }

    @Test func bareReviewModelUsesOnlyOfferingHarnessAndFastCompletionWins() async throws {
        let s = try await Setup()
        defer { s.stop() }
        s.h.server.harnesses = [.kestrel: ReviewHarness()]
        s.h.server.setHarnesses(["kestrel": true])
        try await s.dispatch(.init(title: "Fast review", brief: "Check the change", kind: .review, model: "scratch/reviewer"))
        try await s.settled(1, .done)
        #expect(s.thread(1)?.engine == .kestrel && s.thread(1)?.thinkingLevel == .off)
        #expect(s.record[1]?.model == "kestrel:scratch/reviewer")
        #expect(try await s.news("W1").contains("finished a turn"))
    }

    @Test func incompatibleExplicitEffortIsRejectedBeforeCheckout() async throws {
        let s = try await Setup()
        defer { s.stop() }
        s.h.server.harnesses = [.kestrel: ReviewHarness()]
        s.h.server.setHarnesses(["kestrel": true])
        try await s.dispatch(.init(title: "Review", brief: "Inspect", kind: .review, model: "scratch/reviewer", thinking: .high))
        try await s.settled(1, .failed)
        #expect(s.record[1]?.detail.contains(LaunchInventory.Problem.unsupportedThinking.localizedDescription) == true)
        #expect(try git(["branch", "--list", "orchestrator/*"], in: s.repo).isEmpty)
    }

    @Test func handledCommandCompletesWithoutInventingATurn() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Command", brief: "/session-name info done"))
        try await s.settled(1, .done)
        let news = try await s.news("W1")
        #expect(news.contains("without starting a model turn") && !news.contains("finished a turn"))
        #expect(s.record[1]?.brief == nil && s.record[1]?.model == "pi:stub/model-a")
        #expect(!s.h.broadcasts.current.contains { state in
            state.agents.first(where: { $0.id == s.lead })?.orchestrator?[1]?.state == .working
        })
    }

    @Test func refusedModelDoesNotCreateAReviewCheckoutOrUseFallback() async throws {
        let s = try await Setup()
        defer { s.stop() }
        _ = try await s.desk.perform(.setFallbacks(models: ["pi:stub/model-b"]), from: s.lead)
        try await s.dispatch(.init(title: "Review", brief: "Inspect", kind: .review, model: "pi:missing/model"))
        try await s.settled(1, .failed)
        #expect(s.thread(1) == nil && s.record[1]?.branch == nil)
        #expect(try git(["branch", "--list", "orchestrator/*"], in: s.repo).isEmpty)
        #expect(try await s.news("W1").contains("dispatch again"))
    }

    @Test func provisionAndStatusAreNotProofOfOpeningDelivery() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try await s.dispatch(.init(title: "Review", brief: "stall", kind: .review))
        try await s.runs(1)
        let item = try #require(s.record[1])
        #expect(item.isPending && item.brief == "stall" && s.record.startable.isEmpty)
        #expect(try await s.desk.perform(.status(work: 1), from: s.lead).contains("pending"))
        let checkout = try #require(s.thread(1)?.worktreePath)
        try Data().write(to: URL(fileURLWithPath: checkout).appendingPathComponent("wait"))
        try await s.settled(1, .working)
        #expect(s.record[1]?.brief == nil && s.record[1]?.model == "pi:stub/model-a")
    }

    @Test(arguments: [true, false])
    func failedOpeningTellsLeadAndKeepsWorker(exit: Bool) async throws {
        let s = try await Setup(environment: exit ? ["STUB_PI_STARTUP_EXIT": "1"] : [:])
        defer { s.stop() }
        try await s.dispatch(.init(title: "Worker", brief: exit ? "stall" : "refuse"))
        try await s.settled(1, .failed)
        #expect(s.thread(1) != nil)
        #expect(try await s.news("W1").contains("before retrying"))
        #expect(s.record.startable.isEmpty)
    }

    @Test func openingExitIsSessionFencedAndCannotOverrideFastCompletion() {
        let stopped = SessionID()
        var events = OrchestratorDesk.OpeningEvents()
        events.status = (.working, nil)
        events.exited = stopped
        #expect(events.result(boundTo: stopped)?.0 == .idle)
        #expect(events.result(boundTo: SessionID())?.0 == .working)
        events.status = (.done, nil)
        #expect(events.result(boundTo: stopped)?.0 == .done)
    }

    @Test func earlyExitWhileOpeningIsPendingTellsTheLead() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try await s.dispatch(.init(title: "Early exit", brief: "stall"))
        try await s.runs(1)
        let agent = try #require(s.thread(1))
        let session = try #require(s.h.server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
        // Deliver the same FIFO callbacks as a session exiting before the
        // desk processes the opening receipt, without a timing race.
        s.h.server.onAgentStatus?(agent.id, .idle, nil)
        s.h.server.onSessionExited?(session, SessionExit(code: 1, keepsAgent: true, startProblem: .init(kind: .stopped)))
        let path = try #require(agent.worktreePath)
        try Data().write(to: URL(fileURLWithPath: path).appendingPathComponent("wait"))
        try await s.settled(1, .failed)
        #expect(try await s.news("W1").contains("stopped before reporting completion"))
        #expect(s.record[1]?.threadID == agent.id && s.record[1]?.brief == nil)
    }

    enum FollowUpEnd: CaseIterable { case stopped, replaced, completed }

    @Test(arguments: FollowUpEnd.allCases)
    func followUpExitDuringSave(end: FollowUpEnd) async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Follow up", brief: "refuse"))
        try await s.settled(1, .failed)
        _ = try await s.news("W1")
        let server = s.h.server
        let agent = try #require(s.thread(1))
        let session = try #require(server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)

        // Hold just the desk's writes. The host must be free to reap and rebind the pane.
        let release = Gate(), running = Gate(), done = Gate(), exited = Gate()
        defer { release.open() }
        _ = s.desk.enqueueSave { await release.wait() }
        let status = server.onAgentStatus
        server.onAgentStatus = { id, value, failure in
            status?(id, value, failure)
            guard id == agent.id else { return }
            if value == .working { running.open() }
            if value == .done { done.open() }
        }
        let exit = server.onSessionExited
        server.onSessionExited = { id, result in
            exit?(id, result)
            if id == session && result.keepsAgent && result.startProblem != nil { exited.open() }
        }
        try worker.send(.setAgentStatus(agentID: agent.id, status: .working))
        try await bounded("follow-up working") { await running.wait() }
        if end == .completed {
            try worker.send(.setAgentStatus(agentID: agent.id, status: .done))
            try await bounded("fast completion") { await done.wait() }
        }
        // The scratch stub exits 3; only the real host delivers the exit.
        let sent = await server.enqueueValue { @Sendable in
            server.rpcThread(forAgent: agent.id)?.session.send(.prompt(message: "die"))
        }
        try #require(sent == true)
        try await bounded("stub process exit") { await exited.wait() }
        #expect(s.record[1]?.isPending == true)
        if end == .replaced {
            await server.startThreadPi(agent.id, hosting: s.hosting, checksResume: false)
            let replacement = try #require(server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
            try #require(replacement != session)
            #expect(await server.sessionInfo(sessionID: replacement)?.isAlive == true)
            try await s.runs(1)
        }
        release.open()
        try await s.desk.enqueueSave {}.value
        switch end {
        case .stopped:
            #expect(s.record[1]?.state == .failed)
            #expect(try await s.news("W1").contains("stopped before reporting completion"))
        case .replaced:
            try await s.settled(1, .working)
            #expect(s.record[1]?.state == .working)
            #expect(s.record.updates.isEmpty)
        case .completed:
            try await s.settled(1, .inReview)
            _ = try await s.news("W1")
        }
        #expect(s.record[1]?.threadID == agent.id)
    }

    enum FollowUpFailure: CaseIterable { case resumed, limited, revoked, refused, superseded }

    @Test(arguments: FollowUpFailure.allCases)
    func followUpFailureDuringSave(end: FollowUpFailure) async throws {
        let fallback = end == .refused ? "openai/gpt-5" : "anthropic/claude-opus-4-5"
        let s = try await Setup(environment: ["STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#]) { lead, _ in
            lead.fallbackModels = [fallback]
        }
        defer { s.stop() }
        try await s.dispatch(.init(title: "Failure", brief: "refuse"))
        try await s.settled(1, .failed)
        _ = try await s.news("W1")
        let server = s.h.server
        let id = try #require(s.thread(1)?.id)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        let box = Unchecked(value: worker)
        _ = try await blocking { try box.value.readReply(timeout: .seconds(10)) }

        if end == .resumed {
            try await s.runs(1)
            try await s.settled(1, .working)
        }
        let release = Gate(), done = Gate(), blocked = Gate(), recovered = Gate()
        defer { release.open() }
        _ = s.desk.enqueueSave { await release.wait() }
        let status = server.onAgentStatus
        server.onAgentStatus = { agent, value, failure in
            status?(agent, value, failure)
            guard agent == id else { return }
            if value == .blocked { blocked.open() }
            if value == .done { (failure == nil ? recovered : done).open() }
        }
        if end == .resumed {
            try worker.send(.setAgentStatus(agentID: id, status: .blocked))
            try await bounded("blocked before immediate resume") { await blocked.wait() }
        }
        try worker.send(.setAgentStatus(agentID: id, status: .working))
        let prompt = end == .resumed ? "flaky" : "limit"
        let sent = await server.enqueueValue { @Sendable in
            server.rpcThread(forAgent: id)?.session.send(.prompt(message: prompt))
        }
        try #require(sent == true)
        try await eventuallyOnMain("stub provider failure") {
            server.queue.sync { server.rpcThread(forAgent: id)?.turnFailure != nil }
        }
        try worker.send(.setAgentStatus(agentID: id, status: .done))
        try await bounded("failed completion behind held writes") { await done.wait() }
        #expect(s.record[1]?.state == (end == .resumed ? .working : .waiting))
        if end == .superseded {
            // A second turn on this same session succeeds before the first save.
            try worker.send(.setAgentStatus(agentID: id, status: .working))
            let retried = await server.enqueueValue { @Sendable in
                server.rpcThread(forAgent: id)?.session.send(.prompt(message: "flaky"))
            }
            try #require(retried == true)
            try await eventuallyOnMain("stub recovered") { server.lastAssistantText(id)?.contains("Recovered:") == true }
            try worker.send(.setAgentStatus(agentID: id, status: .done))
            try await bounded("newer completion") { await recovered.wait() }
        }
        if end == .revoked {
            // Change permission before the delayed worker transition is visible.
            let leadID = s.lead
            try await server.commitStateOffQueue { state in
                guard let index = state.agents.firstIndex(where: { $0.id == leadID }) else { return }
                state.agents[index].orchestrator?.fallbackModels = []
            }
        }
        release.open()
        switch end {
        case .resumed:
            try await s.settled(1, .failed)
            #expect(s.record[1]?.detail.contains("529") == true)
        case .limited:
            try await eventuallyOnMain("approved fallback recorded") { s.record[1]?.model == fallback }
            #expect(s.record[1]?.isPending == true)
            guard case .message(_, let text, _) = try await blocking({ try box.value.readReply(timeout: .seconds(10)) }) else {
                Issue.record("missing fallback delivery"); return
            }
            #expect(text.contains("you now run on \(fallback)"))
        case .revoked, .refused:
            try await s.settled(1, .needsYou)
            #expect(s.record[1]?.model != fallback)
            _ = try await s.news("W1")
        case .superseded:
            try await s.settled(1, .inReview)
            _ = try await s.news("W1")
        }
        let actual = await server.enqueueValue { @Sendable in server.rpcThread(forAgent: id)?.model }
        #expect(actual == (end == .limited ? fallback : "stub/model-a"))
    }

    @Test func fallbackHarnessRollbackReportsFailureInsteadOfStayingWorking() async throws {
        let s = try await Setup(environment: ["STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#]) { lead, _ in
            lead.fallbackModels = ["kestrel:scratch/broken"]
        }
        defer { s.stop() }
        s.h.server.harnesses = [
            .kestrel: FallbackTestHarness(offeredModel: "scratch/broken", env: ["STUB_PI_STARTUP_EXIT": "1"]),
        ]
        s.h.server.setHarnesses(["kestrel": true])
        try await s.dispatch(.init(title: "Rollback", brief: "limit"))
        try await s.runs(1)
        let agent = try #require(s.thread(1))
        let beforeSession = try #require(s.h.server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
        try await s.finishes(1)
        try await s.settled(1, .needsYou)
        #expect(try await s.news("W1").contains("needs the person"))
        let afterSession = try #require(s.h.server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
        #expect(afterSession != beforeSession, "failed harness switch must have rolled back onto a new session")
        #expect(s.record[1]?.model == "pi:stub/model-a")
        #expect(s.thread(1)?.engine == nil)
        let server = s.h.server
        let liveModel = await server.enqueueValue { @Sendable in server.rpcThread(forAgent: agent.id)?.model }
        #expect(liveModel == "stub/model-a")
    }

    enum ContinuationDrift: CaseIterable { case modelChanged, sessionReplaced, noClient }

    @Test(arguments: ContinuationDrift.allCases)
    func fallbackContinuationBindsStrictlyToConfirmedSessionAndModel(drift: ContinuationDrift) async throws {
        let s = try await Setup(environment: [
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#,
            "STUB_PI_MODEL_APIS": #"{"stub/model-a":"stub-api"}"#,
        ]) { lead, _ in
            lead.fallbackModels = ["anthropic/claude-opus-4-5"]
        }
        defer { s.stop() }
        try await s.dispatch(.init(title: "Drifted", brief: "limit"))
        try await s.runs(1)
        let server = s.h.server
        let agent = try #require(s.thread(1))
        let originalSession = try #require(server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
        let worker = drift == .noClient ? nil : try ExtensionClient(path: s.h.socketPath)
        defer { worker?.closeConnection() }
        if let worker { try worker.send(.helloAgent(agentID: agent.id)) }
        s.desk.beforeFallbackContinuation = {
            switch drift {
            case .modelChanged:
                guard case .snapshot(let snap) = try? await server.nativeThread(agentID: agent.id, request: .snapshot()) else { return }
                _ = try? await server.nativeThread(agentID: agent.id, request: .setModel(
                    expectedSessionID: snap.piSessionID, generation: snap.generation, operationID: UUID(), model: "stub/model-a"))
            case .sessionReplaced:
                server.killSession(originalSession)
                try? await eventuallyOnMain("original session exited") {
                    server.queue.sync { server.rpcThread(forAgent: agent.id)?.session.isAlive != true }
                }
                await server.startThreadPi(agent.id, hosting: s.hosting, checksResume: false)
                try? await eventuallyOnMain("replacement session servable") {
                    server.queue.sync {
                        guard let thread = server.rpcThread(forAgent: agent.id) else { return false }
                        return thread.session.id != originalSession && thread.isServable
                    }
                }
                // Even if the replacement session runs the same fallback model, it is a different session.
                if case .snapshot(let snap) = try? await server.nativeThread(agentID: agent.id, request: .snapshot()) {
                    _ = try? await server.nativeThread(agentID: agent.id, request: .setModel(
                        expectedSessionID: snap.piSessionID, generation: snap.generation, operationID: UUID(), model: "anthropic/claude-opus-4-5"))
                }
            case .noClient:
                break
            }
        }
        try await s.finishes(1)
        try await s.settled(1, .failed)
        _ = try await s.news("W1")
        if let worker {
            let box = Unchecked(value: worker)
            #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil,
                    "continuation must not be delivered after session or model drift")
        }
        switch drift {
        case .modelChanged, .sessionReplaced:
            #expect(s.record[1]?.model == "pi:stub/model-a")
            #expect(s.record[1]?.detail.contains("session or model changed") == true)
        case .noClient:
            #expect(s.record[1]?.detail.contains("Fallback delivery failed") == true)
        }
    }

    @Test func fallbackPeerReceiptRefusesToDispatchAfterModelDrift() async throws {
        let s = try await Setup(environment: [
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#,
            "STUB_PI_MODEL_APIS": #"{"stub/model-a":"stub-api"}"#,
        ]) { lead, _ in
            lead.fallbackModels = ["anthropic/claude-opus-4-5"]
        }
        defer { s.stop() }
        try await s.dispatch(.init(title: "Late receipt", brief: "limit"))
        try await s.runs(1)
        let server = s.h.server
        let id = try #require(s.thread(1)?.id)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: id))
        try await s.finishes(1)
        try await eventuallyOnMain("fallback recorded") { s.record[1]?.model == "anthropic/claude-opus-4-5" }
        let box = Unchecked(value: worker)
        guard case .message(let deliveryID, let text, _) = try await blocking({ try box.value.readReply(timeout: .seconds(10)) }) else {
            Issue.record("missing fallback delivery"); return
        }
        #expect(text.contains("you now run on anthropic/claude-opus-4-5"))
        guard case .snapshot(let snap) = try await server.nativeThread(agentID: id, request: .snapshot()) else {
            Issue.record("missing snapshot"); return
        }
        let switched = try await server.nativeThread(agentID: id, request: .setModel(
            expectedSessionID: snap.piSessionID, generation: snap.generation, operationID: UUID(), model: "stub/model-a"))
        guard case .accepted = switched else { Issue.record("could not drift model: \(switched)"); return }
        let countBefore = await server.enqueueValue { @Sendable in server.rpcThread(forAgent: id)?.history.count ?? 0 }
        try worker.send(.peerMessageReceived(agentID: id, deliveryID: deliveryID))
        try await Task.sleep(for: .milliseconds(250))
        let after = await server.enqueueValue { @Sendable () -> (running: Bool, count: Int, model: String?) in
            let thread = server.rpcThread(forAgent: id)
            return (thread?.running ?? false, thread?.history.count ?? 0, thread?.model)
        }
        #expect(!after.running && after.count == countBefore && after.model == "stub/model-a")
    }

    @Test func crossHarnessFallbackDeliversToNewHarnessIgnoringStalePiClient() async throws {
        let s = try await Setup(environment: ["STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#]) { lead, _ in
            lead.fallbackModels = ["kestrel:scratch/fallback"]
        }
        defer { s.stop() }
        s.h.server.harnesses = [
            .kestrel: FallbackTestHarness(
                offeredModel: "scratch/fallback",
                env: ["STUB_PI_MODEL": #"{"provider":"scratch","id":"fallback"}"#]
            ),
        ]
        s.h.server.setHarnesses(["kestrel": true])
        try await s.dispatch(.init(title: "Cross harness", brief: "limit"))
        try await s.runs(1)
        let server = s.h.server
        let agent = try #require(s.thread(1))
        let piSession = try #require(server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
        let stalePiClient = try ExtensionClient(path: s.h.socketPath)
        defer { stalePiClient.closeConnection() }
        try stalePiClient.send(.helloAgent(agentID: agent.id))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        #expect(s.record[1]?.model == "kestrel:scratch/fallback")
        #expect(s.thread(1)?.engine == .kestrel)
        let newSession = try #require(server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
        #expect(newSession != piSession)
        let box = Unchecked(value: stalePiClient)
        #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil,
                "stale Pi extension socket must not receive a Kestrel fallback continuation")
    }

    @Test func confirmedFollowUpSurvivesTickAndColdRestart() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Follow up", brief: "refuse"))
        try await s.settled(1, .failed)
        _ = try await s.news("W1")
        let id = try #require(s.thread(1)?.id)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue the task"), from: s.lead)
        await s.desk.tick()
        #expect(s.record[1]?.isPending == true)
        try await s.runs(1)
        try await s.settled(1, .working)
        await s.desk.tick()
        #expect(s.record[1]?.state == .working && s.record[1]?.brief == nil)
        try s.restart()
        try await eventuallyOnMain("cold restart to await continuation") { s.record[1]?.isPending == true }
        await s.desk.tick()
        #expect(s.record[1]?.threadID == id && s.record[1]?.isPending == true)
        #expect(s.record.updates.isEmpty)
    }

    @Test func restartDoesNotReplayAnUnconfirmedOpening() async throws {
        let s = try await Setup { lead, space in
            let work = try lead.add(.init(title: "Interrupted", brief: "Do not replay", spaceID: space), at: Date())
            _ = lead.claim(work, thread: AgentID(), branch: "orchestrator/interrupted", at: Date())
        }
        defer { s.stop() }
        try await s.settled(1, .failed)
        #expect(try await s.news("W1").contains("Delivery is uncertain"))
        #expect(s.record.startable.isEmpty && s.h.server.state.agents.count == 1)
    }

    @Test func startupQuestionDoesNotHoldDispatchAndStopWins() async throws {
        let s = try await Setup(environment: ["STUB_PI_STARTUP_CARD": "1", "STUB_PI_STARTUP_GATE": "wait"])
        defer { s.stop() }
        try await s.dispatch(.init(title: "One", brief: "stall"))
        try await s.settled(1, .needsYou)
        #expect(try await s.news("W1").contains("startup question"))
        try await s.dispatch(.init(title: "Two", brief: "stall"))
        try await s.settled(2, .needsYou)
        try await s.desk.stop(s.lead)
        #expect(s.record.work.map(\.state) == [.stopped, .stopped])
    }

    @Test func independentWorkRunsAtOnceOnBranchesOfItsOwnAndComesBackToTheLead() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "One", brief: "stall"), .init(title: "Two", brief: "stall"))
        for work in 1...2 { try await s.runs(work) }
        #expect(s.thread(1)?.status == .working, "both run together")
        let (one, two) = (try #require(s.thread(1)), try #require(s.thread(2)))
        #expect(one.startedBy?.agentID == s.lead && two.startedBy?.agentID == s.lead, "they nest under the Orchestrator")
        #expect(one.startedBy?.asksFirst == false, "and ask no more than it does")
        #expect(one.worktreePath != nil && two.worktreePath != nil && one.worktreePath != two.worktreePath)
        #expect(one.worktreePath != s.repo.path, "nothing works in the shared checkout")

        try await s.dispatch(.init(title: "Three", brief: "Say hello"))
        try await s.finishes(3)
        try await s.settled(3, .inReview)
        let news = try await s.news("W3")
        #expect(news.contains("Three") && news.contains("finished a turn"))
        try await eventuallyOnMain("told once") { s.record.updates.isEmpty }
    }

    @Test func howeverMuchIsDispatchedAllOfItRunsAtOnce() async throws {
        let s = try await Setup()
        defer { s.stop() }
        _ = try await s.desk.perform(.dispatch(work: (1...12).map { .init(title: "Piece \($0)", brief: "stall") }), from: s.lead)
        for work in 1...12 { try await s.runs(work) }
        #expect((1...12).allSatisfy { s.thread($0)?.status == .working }, "all twelve run together")
        #expect(Set((1...12).compactMap { s.thread($0)?.worktreePath }).count == 12)
    }

    @Test func dependentWorkBuildsOnTheUnmergedBranchAndAMergeClosesItsThread() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "Say hello"), .init(title: "Second", brief: "stall", after: ["First"]))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let first = try #require(s.thread(1)), path = try #require(first.worktreePath)
        try await eventuallyOnMain("the second to start without a merge", timeout: .seconds(30)) { s.thread(2) != nil }

        // Unpushed work keeps the thread, whatever GitHub says.
        let checkout = URL(fileURLWithPath: path)
        try "work\n".write(to: checkout.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 7)
        s.desk.pullRequestSeen(first.id, ThreadPullRequest(ref: ref, state: .merged, headRefName: first.worktreeBranch ?? ""))
        try await s.settled(1, .merged)
        try await eventuallyOnMain("why it was kept") { s.record[1]?.detail.contains("uncommitted") == true }
        #expect(s.thread(1) != nil && FileManager.default.fileExists(atPath: path))
    }

    @Test func aSettledThreadIsClosedWithItsCheckout() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Look into it", brief: "Say hello", kind: .research))
        try await s.finishes(1)
        try await s.settled(1, .done)
        let thread = try #require(s.thread(1)), path = try #require(thread.worktreePath)
        _ = try await s.desk.perform(.finish(work: 1, outcome: .done, note: "It was the cache"), from: s.lead)
        #expect(!s.h.server.state.agents.contains { $0.id == thread.id })
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(s.record[1]?.state == .done && s.record[1]?.detail == "It was the cache", "its row stays")
    }

    @Test func aLimitWithNoApprovedModelWaitsForThePerson() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Limited", brief: "limit"))
        try await s.finishes(1)
        try await s.settled(1, .needsYou)
        #expect(try await s.news("W1").contains("needs the person"))
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.setFallbacks(models: ["made/up"]), from: s.lead) }
    }

    @Test func aLimitMovesWorkToTheApprovedModelAndItGoesOn() async throws {
        let s = try await Setup { lead, _ in
            // The first is the limited provider's own: it can't help.
            lead.fallbackModels = ["stub/model-b", "anthropic/claude-opus-4-5"]
        }
        defer { s.stop() }
        try await s.dispatch(.init(title: "Limited", brief: "limit"))
        try await s.runs(1)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: try #require(s.thread(1)?.id)))
        try await s.finishes(1)
        try await eventuallyOnMain("the work to move", timeout: .seconds(40)) { s.record[1]?.model == "anthropic/claude-opus-4-5" }
        #expect(s.record[1]?.isPending == true)
        let box = Unchecked(value: worker)
        guard case .message(_, let text, _) = try await blocking({ try box.value.readReply(timeout: .seconds(10)) }) else {
            Issue.record("the worker was not told to go on"); return
        }
        #expect(text.contains("you now run on anthropic/claude-opus-4-5"))
        try await s.runs(1)
        try await s.settled(1, .working)
        #expect(s.record.updates.isEmpty, "the lead has nothing to do about it")
    }

    @Test func stopEndsWhatRunsAndKeepsWhatWaitsFromStarting() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Runs", brief: "stall"), .init(title: "Waits", brief: "stall", after: ["Runs"]))
        try await s.runs(1)
        let running = try #require(s.thread(1)?.id)
        #expect(s.record[2]?.state == .waiting, "it follows the first")
        try await s.h.server.stopOrchestrator(s.lead)
        try await eventuallyOnMain("the thread to stop", timeout: .seconds(30)) {
            s.h.server.queue.sync { s.h.server.rpcThread(forAgent: running)?.running == false }
        }
        #expect(s.record.work.map(\.state) == [.stopped, .stopped] && s.record[2]?.threadID == nil)
        await #expect(throws: OrchestratorRefusal.self, "stop is the person's") { try await s.dispatch(.init(title: "More", brief: "x")) }
        try await s.h.server.resumeOrchestrator(s.lead)
        #expect(try await s.news("resumed").contains("W1 Runs"), "the lead takes up what was interrupted")
        #expect(s.record[2]?.state == .waiting, "what never started is back in line behind it")
    }

    /// As after a host that crashed: the thread is there, idle, and this host never saw it work.
    @Test func workARestartInterruptedIsToldToGoOnOnce() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Cut short", brief: "stall"))
        try await eventuallyOnMain("its thread", timeout: .seconds(30)) { s.thread(1) != nil && s.record[1]?.brief == nil }
        try await s.updateHost(tookOver: false) {}
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: try #require(s.thread(1)?.id)))
        let box = Unchecked(value: worker)
        var told: String?
        for _ in 0..<60 where told == nil {
            await s.desk.continueInterrupted(after: 0)
            if case .message(_, let text, _)? = try? await blocking({ try box.value.readReply(timeout: .milliseconds(500)) }) { told = text }
        }
        #expect(told?.contains("restarted while you were working") == true)
        await s.desk.continueInterrupted(after: 0)
        #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil, "once")
    }

    @Test func workGoesOnThroughAHostUpdateWhetherItsTurnEndsDuringOrAfterIt() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Ends during", brief: "Say hello"), .init(title: "Ends after", brief: "Say hello"))
        try await s.runs(1)
        try await s.runs(2)
        try await s.updateHost {
            try await s.finishes(1)
            try await eventuallyOnMain("its turn to end unseen") { s.thread(1)?.status == .done }
            #expect(s.record[1]?.state == .working)
        }
        try await s.settled(1, .inReview)
        #expect(s.record[2]?.state == .working)
        try await s.finishes(2)
        try await s.settled(2, .inReview)
    }

    /// Its page must not go on saying "Running" beside "Work stopped".
    @Test func stoppingEndsTheOrchestratorsOwnTurnToo() async throws {
        let s = try await Setup()
        defer { s.stop() }
        await s.h.server.startThreadPi(s.lead, hosting: s.hosting)
        let server = s.h.server, lead = s.lead
        func running() -> Bool? { server.queue.sync { server.rpcThread(forAgent: lead)?.running } }
        var ready: NativeThreadSnapshot?
        for _ in 0..<100 where ready == nil {
            if case .snapshot(let now)? = try? await server.nativeThread(agentID: lead, request: .snapshot()) { ready = now }
            else { try await Task.sleep(for: .milliseconds(100)) }
        }
        let now = try #require(ready, "the Orchestrator could not be read")
        let sent = try await server.nativeThread(agentID: lead, request: .send(
            expectedSessionID: now.piSessionID, generation: now.generation, operationID: UUID(), text: "stall", delivery: .steer))
        if case .failure(_, let message) = sent { Issue.record("not sent: \(message)") }
        try await eventuallyOnMain("its turn to run", timeout: .seconds(30)) { running() == true }
        try await server.stopOrchestrator(lead)
        try await eventuallyOnMain("its turn to end", timeout: .seconds(30)) { running() == false }
        #expect(s.record.stopped)
    }

    @Test func anOrdinaryThreadCannotDispatch() async throws {
        let s = try await Setup()
        defer { s.stop() }
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.dispatch(work: [.init(title: "x", brief: "y")]), from: AgentID()) }
    }
}
