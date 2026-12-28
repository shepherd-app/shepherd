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
        let h: ScratchServer
        let root: URL
        let repo: URL
        let lead = AgentID()
        let mail: ExtensionClient
        /// Read from the server, never held: a desk the host let go of must not go on hearing threads.
        var desk: OrchestratorDesk { h.server.orchestratorDesk! }
        let hosting: ThreadHosting
        private var reporters: [Int: ExtensionClient] = [:]

        init(modelCatalog: SessionServer.ModelCatalog? = nil, isolatedPi: Bool = false) async throws {
            try StubPi.installAsEngine()
            if isolatedPi || modelCatalog != nil {
                let dir = try makeScratchDirectory("srv")
                let pi = isolatedPi ? PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path) : .app
                h = try ScratchServer(dir: dir, modelCatalog: modelCatalog ?? { ScratchServer.standInModels }, pi: pi)
            } else {
                h = try ScratchServer.fresh()
            }
            root = try makeScratchDirectory("orch")
            repo = root.appendingPathComponent("shop")
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            try "# shop\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            for args in [["init", "-q", "-b", "main"], ["config", "user.name", "Shepherd Tests"], ["config", "user.email", "tests@example.com"],
                         ["add", "."], ["commit", "-qm", "initial"]] { _ = try git(args, in: repo) }
            let hosting = ThreadHosting(defaults: {
                ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head,
                                       worktreeFetchBeforeCreate: false)
            }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) })
            self.hosting = hosting
            h.server.serveThreads(hosting)
            let space = Space(name: "Shop", path: repo.path)
            try await h.server.addSpace(space)
            let pane = LeafPane(cwd: repo.path, agentID: lead)
            let tab = Tab(spaceID: space.id, order: 0, layout: .leaf(pane))
            var agent = Agent(id: lead, name: "Shop work", spaceID: space.id, tabID: tab.id, paneID: pane.id)
            agent.orchestrator = OrchestratorLead()
            try await h.server.addAgent(agent, withTab: tab)
            mail = try ExtensionClient(path: h.socketPath)
            try mail.send(.helloAgent(agentID: lead))
            h.server.serveOrchestrators(hosting)
            _ = try #require(h.server.orchestratorDesk)
        }

        /// The host becomes a new build in place: `meanwhile` happens with no desk there to see it.
        func updateHost(_ meanwhile: () async throws -> Void) async throws {
            weak var last = h.server.orchestratorDesk
            h.server.orchestratorDesk = nil
            try await eventuallyOnMain("the last build's desk to be gone") { last == nil }
            try await meanwhile()
            h.server.serveOrchestrators(hosting, tookOver: true)
        }

        /// The next message to the lead that says `words`.
        func news(_ words: String) async throws -> String {
            let client = Unchecked(value: mail)
            while true {
                if case .message(let id, let text, _) = try await blocking({ try client.value.readReply(timeout: .seconds(30)) }) {
                    try mail.send(.peerMessageReceived(agentID: lead, deliveryID: id))
                    if text.contains(words) { return text }
                }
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

        /// A follow-up turn ends once the stub answers it: the last message is no longer `before` and the run
        /// settled. Waiting on the opening reply instead would end the turn before the stub answers.
        func finishesAfter(_ work: Int, _ before: String?) async throws {
            try await runs(work)
            let id = try #require(record[work]?.threadID)
            try await eventuallyOnMain("W\(work)'s turn to end", timeout: .seconds(30)) {
                self.h.server.lastAssistantText(id) != before
                    && self.h.server.queue.sync { self.h.server.rpcThread(forAgent: id)?.running == false }
            }
            try reporters[work]?.send(.setAgentStatus(agentID: id, status: .done))
        }

        /// A follow-up turn the desk started on its own (a move's continuation) ends once its prompt reached the
        /// harness's stub log and its run settled: the test never sees the turn begin, so the log line is the
        /// start signal. `marker` is prompt text that turn alone carries.
        func finishesFollowUp(_ work: Int, logged marker: String, in log: URL) async throws {
            try await runs(work)
            let id = try #require(record[work]?.threadID)
            try await eventuallyOnMain("W\(work)'s turn to run and settle", timeout: .seconds(30)) {
                ((try? String(contentsOf: log, encoding: .utf8)) ?? "").contains(marker)
                    && self.h.server.queue.sync { self.h.server.rpcThread(forAgent: id)?.running == false }
            }
            try reporters[work]?.send(.setAgentStatus(agentID: id, status: .done))
        }

        func mailStatus(_ status: AgentStatus) async throws {
            try mail.send(.setAgentStatus(agentID: lead, status: status))
            try await eventuallyOnMain("lead status") { self.h.server.state.agents.first { $0.id == self.lead }?.status == status }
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

    @Test func manyDispatchedItemsStartInBoundedWavesButAllRun() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let gauge = Locked((current: 0, high: 0))
        let create = try #require(s.h.server.onRemoteCreateAgent)
        s.h.server.onRemoteCreateAgent = { request, completion in
            gauge.withValue { $0.current += 1; $0.high = max($0.high, $0.current) }
            create(request) { result in
                gauge.withValue { $0.current -= 1 }
                completion(result)
            }
        }
        _ = try await s.desk.perform(.dispatch(work: (1...8).map { .init(title: "Piece \($0)", brief: "stall") }), from: s.lead)
        for work in 1...8 { try await s.runs(work) }
        #expect((1...8).allSatisfy { s.thread($0)?.status == .working }, "all eight run")
        let high = gauge.withValue { $0.high }
        #expect(high <= OrchestratorDesk.maxConcurrentStarts, "launches run at most \(OrchestratorDesk.maxConcurrentStarts) at once, saw \(high)")
        #expect(high >= 2, "starts still overlap, saw a high of \(high)")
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
        let catalog = ModelListing(models: ["stub/model-a", "stub/model-b", "anthropic/claude-sonnet"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        // The first is the limited provider's own: it can't help.
        _ = try await s.desk.perform(.setFallbacks(models: ["stub/model-b", "anthropic/claude-sonnet"]), from: s.lead)
        try await s.dispatch(.init(title: "Limited", brief: "limit"))
        try await s.runs(1)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: try #require(s.thread(1)?.id)))
        try await s.finishes(1)
        try await eventuallyOnMain("the work to move", timeout: .seconds(40)) { s.record[1]?.model == "anthropic/claude-sonnet" }
        #expect(s.record[1]?.state == .working)
        let box = Unchecked(value: worker)
        guard case .message(_, let text, _) = try await blocking({ try box.value.readReply(timeout: .seconds(10)) }) else {
            Issue.record("the worker was not told to go on"); return
        }
        #expect(text.contains("you now run on anthropic/claude-sonnet"))
        #expect(s.record.updates.isEmpty, "the lead has nothing to do about it")
    }

    private struct StubHarness: AgentHarness {
        let id: AgentEngine
        let name: String
        let note = "Stub"
        let listed: [String]
        let logFile: URL?
        /// Models the harness lists but then refuses to run, as one whose discovery failed between listing and switch.
        let refused: Set<String>
        init(id: AgentEngine, name: String, models: [String], logFile: URL? = nil, refused: Set<String> = []) {
            self.id = id
            self.name = name
            self.listed = models
            self.logFile = logFile
            self.refused = refused
        }

        func models() -> ModelListing { ModelListing(models: listed, defaultModel: listed.first) }
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func check(model: String) throws {
            if refused.contains(model) { throw HarnessProblem(description: "The stub \(id.rawValue) harness refuses \(model).") }
        }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            var env: [String: String] = ["SHEPHERD_HARNESS_ENGINE": id.rawValue]
            if let logFile { env["STUB_PI_LOG"] = logFile.path }
            if let model = launch.model {
                let parts = model.split(separator: "/", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    env["STUB_PI_MODEL"] = #"{"provider":"\#(parts[0])","id":"\#(parts[1])"}"#
                }
            }
            return SessionCommand(argv: ["/usr/bin/env", "python3", StubPi.path], env: env)
        }
    }

    private func activateScratchRuntime(_ engine: AgentEngine, in serverDir: URL) throws {
        let version = engine == .muse ? "1.0.0-R1.0" : "1.0.0"
        let root = serverDir.appendingPathComponent("harnesses/\(engine.rawValue)", isDirectory: true)
        let versionDir = root.appendingPathComponent("versions/\(version)", isDirectory: true)
        let binary: URL
        if engine == .claude {
            try FileManager.default.createDirectory(at: versionDir, withIntermediateDirectories: true)
            binary = versionDir.appendingPathComponent("claude")
        } else {
            let helpers = versionDir.appendingPathComponent("Helpers", isDirectory: true)
            try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
            binary = helpers.appendingPathComponent(engine.rawValue)
        }
        try "#!/bin/sh\nexit 0\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        try Data(#"{"active":"\#(version)"}"#.utf8).write(to: root.appendingPathComponent("current.json"), options: .atomic)
    }

    /// Parks a provider move at one point: records every visit, suspends at the parked point until released.
    @MainActor private final class MoveGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var arrived: OrchestratorDesk.MoveGatePoint?
        func visit(_ point: OrchestratorDesk.MoveGatePoint) { arrived = point }
        func park() async { await withCheckedContinuation { c in continuation = c } }
        func release() { continuation?.resume(); continuation = nil }
    }

    /// A lead with a Muse fallback, its worker's first turn printing quota and the move parked at `point`.
    /// The caller clears `moveGate` and stops the setup.
    @MainActor
    private func parkedQuotaMove(at point: OrchestratorDesk.MoveGatePoint) async throws -> (s: Setup, gate: MoveGate, worker: AgentID, museLog: URL) {
        let catalog = ModelListing(models: ["anthropic/claude-opus-4-5"], defaultModel: "anthropic/claude-opus-4-5")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        let museLog = s.root.appendingPathComponent("muse.log")
        try configureMultiHarnesses(on: s, museLog: museLog)
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": false, "kestrel": false, "claude": false, "codex": false])
        _ = try await s.desk.perform(.setFallbacks(models: ["muse:meta/muse-spark-1.3"]), from: s.lead)
        let gate = MoveGate()
        s.desk.moveGate = { [gate] arrived in gate.visit(arrived); if arrived == point { await gate.park() } }
        do {
            try await s.dispatch(.init(title: "Gated quota", brief: "quota-text", model: "anthropic/claude-opus-4-5"))
            try await s.finishes(1)
            try await eventuallyOnMain("the move to park", timeout: .seconds(30)) { gate.arrived == point }
        } catch {
            s.desk.moveGate = nil
            s.stop()
            throw error
        }
        let worker = try #require(s.thread(1)?.id)
        return (s, gate, worker, museLog)
    }

    private func configureMultiHarnesses(on s: Setup, museLog: URL? = nil, antigravityLog: URL? = nil) throws {
        let server = s.h.server
        try activateScratchRuntime(.muse, in: s.h.dir)
        try activateScratchRuntime(.claude, in: s.h.dir)
        try activateScratchRuntime(.kestrel, in: s.h.dir)
        server.harnessOffer.antigravity = AntigravityDiscovery(runtimes: nil, found: .ready(version: "1.0.0", binary: URL(fileURLWithPath: "/usr/bin/true")))
        server.harnessOffer.codex = CodexDiscovery(runtimes: nil, found: .ready(version: "1.0.0", binary: URL(fileURLWithPath: "/usr/bin/true")))
        server.harnesses = [
            .muse: StubHarness(id: .muse, name: "Muse", models: ["meta/muse-spark-1.3", "meta/muse-wonder-1.0"], logFile: museLog),
            .antigravity: StubHarness(id: .antigravity, name: "Antigravity", models: ["google/gemini-4-neon-high"], logFile: antigravityLog),
            .kestrel: StubHarness(id: .kestrel, name: "Kestrel", models: ["anthropic/claude-sonnet"]),
            .claude: StubHarness(id: .claude, name: "Claude", models: ["anthropic/claude-opus-4-6"]),
            .codex: StubHarness(id: .codex, name: "Codex", models: ["openai/gpt-5.4"]),
        ]
    }

    @Test func setFallbacksAcceptsMultiHarnessModelsAndRejectsUnknownOrDisabled() async throws {
        let catalog = ModelListing(models: ["anthropic/claude-sonnet"], defaultModel: "anthropic/claude-sonnet")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        try configureMultiHarnesses(on: s)

        // Pi disabled, only Muse and Antigravity enabled.
        s.h.server.setHarnesses(["pi": false, "muse": true, "antigravity": true, "kestrel": false, "claude": false, "codex": false])
        let saved = try await s.desk.perform(.setFallbacks(models: ["muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high"]), from: s.lead)
        #expect(saved.contains("muse:meta/muse-spark-1.3, then antigravity:google/gemini-4-neon-high"))
        #expect(s.record.fallbackModels == ["muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high"])

        // Disabled harness and Pi models while Pi is off are rejected, as are unknown models.
        await #expect(throws: OrchestratorRefusal.self) {
            try await s.desk.perform(.setFallbacks(models: ["anthropic/claude-sonnet"]), from: s.lead)
        }
        await #expect(throws: OrchestratorRefusal.self) {
            try await s.desk.perform(.setFallbacks(models: ["kestrel:anthropic/claude-sonnet"]), from: s.lead)
        }
        await #expect(throws: OrchestratorRefusal.self) {
            try await s.desk.perform(.setFallbacks(models: ["muse:meta/does-not-exist"]), from: s.lead)
        }

        // All harnesses enabled: accepts every harness and canonicalizes explicit pi: prefix.
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": true, "kestrel": true, "claude": true, "codex": true])
        _ = try await s.desk.perform(.setFallbacks(models: [
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
            "kestrel:anthropic/claude-sonnet",
            "claude:anthropic/claude-opus-4-6",
            "codex:openai/gpt-5.4",
            "pi:anthropic/claude-sonnet",
        ]), from: s.lead)
        #expect(s.record.fallbackModels == [
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
            "kestrel:anthropic/claude-sonnet",
            "claude:anthropic/claude-opus-4-6",
            "codex:openai/gpt-5.4",
            "anthropic/claude-sonnet",
        ])

        let cleared = try await s.desk.perform(.setFallbacks(models: []), from: s.lead)
        #expect(cleared == "Work waits when its provider is limited.")
        #expect(s.record.fallbackModels.isEmpty)
    }

    @Test func aLimitMovesWorkAcrossHarnessesAndSkipsSameProviderOrUnavailableModels() async throws {
        let piModel = "anthropic/claude-opus-4-5"
        let catalog = ModelListing(models: [piModel], defaultModel: piModel)
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        let museLog = s.root.appendingPathComponent("muse.log")
        let agyLog = s.root.appendingPathComponent("agy.log")
        try configureMultiHarnesses(on: s, museLog: museLog, antigravityLog: agyLog)
        s.h.server.setHarnesses(["pi": true, "claude": true, "muse": true, "antigravity": true, "kestrel": false, "codex": false])

        _ = try await s.desk.perform(.setFallbacks(models: [
            "claude:anthropic/claude-opus-4-6",
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
        ]), from: s.lead)

        // 1. Pi (anthropic) hits limit -> skips claude:anthropic/... (same provider) and switches to Muse (meta).
        try await s.dispatch(.init(title: "Cross harness", brief: "limit", model: piModel))
        try await s.finishes(1)
        try await eventuallyOnMain("W1 to move from Pi to Muse", timeout: .seconds(40)) {
            s.record[1]?.model == "muse:meta/muse-spark-1.3" && s.thread(1)?.engine == .muse
        }
        try await eventuallyOnMain("Muse to receive continuation prompt", timeout: .seconds(30)) {
            ((try? String(contentsOf: museLog, encoding: .utf8)) ?? "").contains("you now run on muse:meta/muse-spark-1.3")
        }

        // 2. Disable Muse so its saved fallback is now unavailable -> skips same provider AND unavailable Muse, switches to Antigravity (google).
        s.h.server.setHarnesses(["pi": true, "claude": true, "muse": false, "antigravity": true, "kestrel": false, "codex": false])
        try await s.dispatch(.init(title: "Skip unavailable", brief: "limit", model: piModel))
        try await s.finishes(2)
        try await eventuallyOnMain("W2 to skip unavailable Muse and move to Antigravity", timeout: .seconds(40)) {
            s.record[2]?.model == "antigravity:google/gemini-4-neon-high" && s.thread(2)?.engine == .antigravity
        }
        try await eventuallyOnMain("Antigravity to receive continuation prompt", timeout: .seconds(30)) {
            ((try? String(contentsOf: agyLog, encoding: .utf8)) ?? "").contains("you now run on antigravity:google/gemini-4-neon-high")
        }

        // 3. Non-Pi to non-Pi (Muse meta -> Antigravity google) with Pi disabled.
        s.h.server.setHarnesses(["pi": false, "claude": false, "muse": true, "antigravity": true, "kestrel": false, "codex": false])
        _ = try await s.desk.perform(.setFallbacks(models: [
            "muse:meta/muse-wonder-1.0",
            "antigravity:google/gemini-4-neon-high",
        ]), from: s.lead)
        try await s.dispatch(.init(title: "Meta to Google", brief: "limit", model: "muse:meta/muse-spark-1.3"))
        try await eventuallyOnMain("W3 to move from Muse to Antigravity", timeout: .seconds(40)) {
            s.record[3]?.model == "antigravity:google/gemini-4-neon-high" && s.thread(3)?.engine == .antigravity
        }
    }

    @Test func printedQuotaMovesWorkWithoutAFailedTurn() async throws {
        let catalog = ModelListing(models: ["anthropic/claude-sonnet"], defaultModel: "anthropic/claude-sonnet")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        try configureMultiHarnesses(on: s)
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": false, "kestrel": false, "claude": false, "codex": false])
        _ = try await s.desk.perform(.setFallbacks(models: ["muse:meta/muse-spark-1.3"]), from: s.lead)

        // The turn ends well, but only to print the provider's quota notice, as Antigravity does: the work still
        // moves providers in place instead of being reported as finished.
        try await s.dispatch(.init(title: "Printed quota", brief: "quota-text", model: "anthropic/claude-opus-4-5"))
        try await eventuallyOnMain("W1's thread", timeout: .seconds(30)) { s.thread(1) != nil }
        let worker = try #require(s.thread(1)?.id)
        let branch = s.record[1]?.branch
        let worktree = s.thread(1)?.worktreePath
        let agentsBefore = s.h.server.state.agents.count
        try await s.finishes(1)
        try await eventuallyOnMain("W1 to move from Pi to Muse on its printed quota", timeout: .seconds(40)) {
            s.record[1]?.model == "muse:meta/muse-spark-1.3" && s.thread(1)?.engine == .muse
        }
        #expect(s.record[1]?.threadID == worker, "the same live worker thread moves, in place")
        #expect(s.record[1]?.branch == branch, "its branch is unchanged")
        #expect(s.thread(1)?.worktreePath == worktree, "its worktree is unchanged")
        #expect(s.h.server.state.agents.count == agentsBefore, "no duplicate thread is started")
        #expect(s.record[1]?.state == .working, "the work goes on rather than settling")
        #expect(s.record.updates.isEmpty, "the lead is not interrupted by the move")
        #expect(s.record.work.count == 1, "no duplicate work item is dispatched")
    }

    @Test func printedQuotaWithNoFallbackWaitsForThePerson() async throws {
        let catalog = ModelListing(models: ["anthropic/claude-sonnet"], defaultModel: "anthropic/claude-sonnet")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        try configureMultiHarnesses(on: s)
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": false, "kestrel": false, "claude": false, "codex": false])
        // No fallbacks approved: the printed notice waits for the person rather than settling as finished.
        try await s.dispatch(.init(title: "Quota without fallback", brief: "quota-text", model: "anthropic/claude-opus-4-5"))
        try await s.finishes(1)
        try await eventuallyOnMain("W1 to wait for the person", timeout: .seconds(40)) {
            s.record[1]?.state == .needsYou
        }
        #expect(s.record[1]?.model == "anthropic/claude-opus-4-5")
        #expect(s.record.updates.contains { $0.work == 1 && $0.kind == .needsYou }, "the lead hears it needs the person")
        #expect(!s.record.updates.contains { $0.work == 1 && $0.kind == .finished }, "it never settles as successful")
    }

    @Test func printedQuotaThatCannotMoveRecordsFailure() async throws {
        let catalog = ModelListing(models: ["anthropic/claude-sonnet"], defaultModel: "anthropic/claude-sonnet")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        try configureMultiHarnesses(on: s)
        // Muse lists the fallback but refuses to run it: the move fails and the turn records as failed, not finished.
        s.h.server.harnesses[.muse] = StubHarness(id: .muse, name: "Muse", models: ["meta/muse-spark-1.3"], refused: ["meta/muse-spark-1.3"])
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": false, "kestrel": false, "claude": false, "codex": false])
        _ = try await s.desk.perform(.setFallbacks(models: ["muse:meta/muse-spark-1.3"]), from: s.lead)
        try await s.dispatch(.init(title: "Unmovable quota", brief: "quota-text", model: "anthropic/claude-opus-4-5"))
        try await s.finishes(1)
        try await eventuallyOnMain("W1 to record its printed quota as failed", timeout: .seconds(40)) {
            s.record[1]?.state == .failed
        }
        #expect(s.record[1]?.model == "anthropic/claude-opus-4-5", "the work stays on its model")
        #expect(s.thread(1)?.engine != .muse, "the thread never moves")
        #expect(s.record[1]?.detail == OrchestratorText.limitUnmoved, "a fixed sanitized reason, never the turn's words")
        #expect(s.record.updates.contains { $0.work == 1 && $0.kind == .failed }, "the lead hears it failed")
        #expect(!(s.record.updates.map(\.text).joined().contains("Individual quota reached")), "the notice never reaches the lead")
        #expect(!s.record.updates.contains { $0.work == 1 && $0.kind == .finished }, "it never settles as successful")
    }

    @Test func repeatedIdenticalPrintedQuotaMovesAgain() async throws {
        let catalog = ModelListing(models: ["anthropic/claude-opus-4-5"], defaultModel: "anthropic/claude-opus-4-5")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        try configureMultiHarnesses(on: s)
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": true, "kestrel": false, "claude": false, "codex": false])
        _ = try await s.desk.perform(.setFallbacks(models: [
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
        ]), from: s.lead)
        try await s.dispatch(.init(title: "Repeat quota", brief: "quota-text", model: "anthropic/claude-opus-4-5"))
        try await s.finishes(1)
        try await eventuallyOnMain("W1 to move from Pi to Muse", timeout: .seconds(40)) {
            s.record[1]?.model == "muse:meta/muse-spark-1.3" && s.thread(1)?.engine == .muse
        }
        let worker = try #require(s.thread(1)?.id)
        let branch = s.record[1]?.branch
        // Let the continuation turn on Muse settle before sending again, so the next quota turn stands alone.
        let moved = try #require(s.h.server.lastAssistantText(worker))
        try await eventuallyOnMain("the continuation turn to settle", timeout: .seconds(30)) {
            s.h.server.lastAssistantText(worker) != moved
                && s.h.server.queue.sync { s.h.server.rpcThread(forAgent: worker)?.running == false }
        }
        // The moved worker hits the same quota again, printing the identical notice as a new turn: still new.
        let settled = s.h.server.lastAssistantText(worker)
        _ = try await s.desk.perform(.send(work: 1, text: "quota-text"), from: s.lead)
        try await s.finishesAfter(1, settled)
        try await eventuallyOnMain("W1 to move from Muse to Antigravity on the repeated notice", timeout: .seconds(40)) {
            s.record[1]?.model == "antigravity:google/gemini-4-neon-high" && s.thread(1)?.engine == .antigravity
        }
        #expect(s.record[1]?.threadID == worker, "the same live worker thread moves, in place")
        #expect(s.record[1]?.branch == branch, "its branch is unchanged")
        #expect(s.record.work.count == 1, "no duplicate work item is dispatched")
    }

    @Test func repeatedIdenticalQuotaAfterWaitingMovesAgain() async throws {
        let catalog = ModelListing(models: ["anthropic/claude-opus-4-5"], defaultModel: "anthropic/claude-opus-4-5")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        let museLog = s.root.appendingPathComponent("muse.log")
        try configureMultiHarnesses(on: s, museLog: museLog)
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": true, "kestrel": false, "claude": false, "codex": false])
        _ = try await s.desk.perform(.setFallbacks(models: ["muse:meta/muse-spark-1.3"]), from: s.lead)
        try await s.dispatch(.init(title: "Repeat quota", brief: "quota-text", model: "anthropic/claude-opus-4-5"))
        try await s.finishes(1)
        try await eventuallyOnMain("W1 to move from Pi to Muse", timeout: .seconds(40)) {
            s.record[1]?.model == "muse:meta/muse-spark-1.3" && s.thread(1)?.engine == .muse
        }
        let worker = try #require(s.thread(1)?.id)
        let branch = s.record[1]?.branch
        let moved = try #require(s.h.server.lastAssistantText(worker))
        try await eventuallyOnMain("the continuation turn to settle", timeout: .seconds(30)) {
            s.h.server.lastAssistantText(worker) != moved
                && s.h.server.queue.sync { s.h.server.rpcThread(forAgent: worker)?.running == false }
        }
        // Only the same provider left to move to: the next identical notice waits for the person, and the
        // one after that — same words, but its own turn's — still counts as new once approved.
        _ = try await s.desk.perform(.setFallbacks(models: ["muse:meta/muse-wonder-1.0"]), from: s.lead)
        let settled = s.h.server.lastAssistantText(worker)
        _ = try await s.desk.perform(.send(work: 1, text: "quota-text"), from: s.lead)
        try await s.finishesAfter(1, settled)
        try await s.settled(1, .needsYou)
        _ = try await s.desk.perform(.setFallbacks(models: ["antigravity:google/gemini-4-neon-high"]), from: s.lead)
        _ = try await s.desk.perform(.send(work: 1, text: "quota-text again"), from: s.lead)
        try await s.finishesFollowUp(1, logged: "quota-text again", in: museLog)
        try await eventuallyOnMain("W1 to move from Muse to Antigravity on the repeated notice", timeout: .seconds(40)) {
            s.record[1]?.model == "antigravity:google/gemini-4-neon-high" && s.thread(1)?.engine == .antigravity
        }
        #expect(s.record[1]?.threadID == worker, "the same live worker thread moves, in place")
        #expect(s.record[1]?.branch == branch, "its branch is unchanged")
        #expect(s.record.work.count == 1, "no duplicate work item is dispatched")
    }

    @Test func unrelatedFailureAfterQuotaMoveDoesNotMoveAgain() async throws {
        let catalog = ModelListing(models: ["anthropic/claude-opus-4-5"], defaultModel: "anthropic/claude-opus-4-5")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        try configureMultiHarnesses(on: s)
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": true, "kestrel": false, "claude": false, "codex": false])
        _ = try await s.desk.perform(.setFallbacks(models: [
            "muse:meta/muse-spark-1.3",
            "antigravity:google/gemini-4-neon-high",
        ]), from: s.lead)
        try await s.dispatch(.init(title: "Flaky quota", brief: "quota-text", model: "anthropic/claude-opus-4-5"))
        try await s.finishes(1)
        try await eventuallyOnMain("W1 to move from Pi to Muse", timeout: .seconds(40)) {
            s.record[1]?.model == "muse:meta/muse-spark-1.3" && s.thread(1)?.engine == .muse
        }
        let worker = try #require(s.thread(1)?.id)
        let moved = try #require(s.h.server.lastAssistantText(worker))
        try await eventuallyOnMain("the continuation turn to settle", timeout: .seconds(30)) {
            s.h.server.lastAssistantText(worker) != moved
                && s.h.server.queue.sync { s.h.server.rpcThread(forAgent: worker)?.running == false }
        }
        // Another fallback is approved, so a stale read of a previous turn's notice would move. The next
        // turn instead fails on its own account: the work fails with that reason and stays put.
        let settled = s.h.server.lastAssistantText(worker)
        _ = try await s.desk.perform(.send(work: 1, text: "flaky"), from: s.lead)
        try await s.finishesAfter(1, settled)
        try await s.settled(1, .failed)
        #expect(s.record[1]?.model == "muse:meta/muse-spark-1.3", "an unrelated failure never moves the work")
        #expect(s.record[1]?.detail == "529 overloaded", "the failure keeps its own reason")
        #expect(!(s.record.updates.map(\.text).joined().contains("quota")), "no quota news for a flaky turn")
    }

    @Test func fencedQuotaExampleFinishesNormally() async throws {
        let catalog = ModelListing(models: ["anthropic/claude-opus-4-5"], defaultModel: "anthropic/claude-opus-4-5")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        try configureMultiHarnesses(on: s)
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": false, "kestrel": false, "claude": false, "codex": false])
        // A fallback is approved, so a false positive would move: the fenced example must not.
        _ = try await s.desk.perform(.setFallbacks(models: ["muse:meta/muse-spark-1.3"]), from: s.lead)
        try await s.dispatch(.init(title: "Fenced quota", brief: "quota-fenced", model: "anthropic/claude-opus-4-5"))
        try await s.finishes(1)
        try await eventuallyOnMain("W1 to finish its turn", timeout: .seconds(30)) {
            s.record[1]?.state == .inReview
        }
        #expect(s.record[1]?.model == "anthropic/claude-opus-4-5", "the work stays on its model")
        #expect(s.thread(1)?.engine != .muse, "the thread never moves")
        #expect(s.record.updates.contains { $0.work == 1 && $0.kind == .finished }, "the lead hears it finished")
    }

    @Test @MainActor func stopAtCatalogSendsNoContinuation() async throws {
        let (s, gate, worker, museLog) = try await parkedQuotaMove(at: .catalog)
        defer { gate.release(); s.desk.moveGate = nil; s.stop() }
        try await s.h.server.stopOrchestrator(s.lead)
        gate.release()
        try await eventuallyOnMain("the fenced move to give up", timeout: .seconds(30)) { gate.arrived == .fenced }
        #expect(s.record[1]?.state == .stopped, "stopped work is never overwritten")
        #expect(s.record[1]?.model == "anthropic/claude-opus-4-5", "no switch happens")
        #expect(s.record.updates.isEmpty, "no news for stopped work")
        #expect(!((try? String(contentsOf: museLog, encoding: .utf8)) ?? "").contains("you now run on"), "zero continuation")
        #expect(s.thread(1)?.id == worker)
    }

    @Test @MainActor func stopAtMoveSendsNoContinuation() async throws {
        let (s, gate, worker, museLog) = try await parkedQuotaMove(at: .move)
        defer { gate.release(); s.desk.moveGate = nil; s.stop() }
        try await s.h.server.stopOrchestrator(s.lead)
        gate.release()
        try await eventuallyOnMain("the fenced move to give up", timeout: .seconds(30)) { gate.arrived == .fenced }
        #expect(s.record[1]?.state == .stopped, "stopped work is never overwritten")
        #expect(s.record[1]?.model == "anthropic/claude-opus-4-5", "no switch happens")
        #expect(s.record.updates.isEmpty, "no news for stopped work")
        #expect(!((try? String(contentsOf: museLog, encoding: .utf8)) ?? "").contains("you now run on"), "zero continuation")
        #expect(s.thread(1)?.id == worker)
    }

    @Test @MainActor func stopAtDeliverSendsNoContinuation() async throws {
        let (s, gate, worker, museLog) = try await parkedQuotaMove(at: .deliver)
        defer { gate.release(); s.desk.moveGate = nil; s.stop() }
        try await s.h.server.stopOrchestrator(s.lead)
        gate.release()
        try await eventuallyOnMain("the fenced move to give up", timeout: .seconds(30)) { gate.arrived == .fenced }
        #expect(s.record[1]?.state == .stopped, "stopped work is never overwritten")
        #expect(s.record[1]?.model == "muse:meta/muse-spark-1.3", "the switch already happened and stays truthful")
        #expect(s.record.updates.isEmpty, "no news for stopped work")
        #expect(!((try? String(contentsOf: museLog, encoding: .utf8)) ?? "").contains("you now run on"), "zero continuation")
        #expect(s.thread(1)?.id == worker)
    }

    @Test @MainActor func stopThenResumeAtCatalogMovesNothing() async throws {
        let (s, gate, _, museLog) = try await parkedQuotaMove(at: .catalog)
        defer { gate.release(); s.desk.moveGate = nil; s.stop() }
        try await s.h.server.stopOrchestrator(s.lead)
        try await s.h.server.resumeOrchestrator(s.lead)
        gate.release()
        try await eventuallyOnMain("the fenced move to give up", timeout: .seconds(30)) { gate.arrived == .fenced }
        #expect(s.record[1]?.state == .stopped, "the stale move never revives the work")
        #expect(s.record[1]?.model == "anthropic/claude-opus-4-5", "no switch happens")
        #expect(!((try? String(contentsOf: museLog, encoding: .utf8)) ?? "").contains("you now run on"), "zero continuation")
    }

    @Test @MainActor func stopThenResumeAtDeliverMovesNothing() async throws {
        let (s, gate, _, museLog) = try await parkedQuotaMove(at: .deliver)
        defer { gate.release(); s.desk.moveGate = nil; s.stop() }
        try await s.h.server.stopOrchestrator(s.lead)
        try await s.h.server.resumeOrchestrator(s.lead)
        gate.release()
        try await eventuallyOnMain("the fenced move to give up", timeout: .seconds(30)) { gate.arrived == .fenced }
        #expect(s.record[1]?.state == .stopped, "the stale move never revives the work")
        #expect(s.record[1]?.model == "muse:meta/muse-spark-1.3", "the switch already happened and stays truthful")
        #expect(!((try? String(contentsOf: museLog, encoding: .utf8)) ?? "").contains("you now run on"), "zero continuation")
    }

    @Test @MainActor func deletedThreadAtDeliverFailsWithoutForwarding() async throws {
        let (s, gate, worker, museLog) = try await parkedQuotaMove(at: .deliver)
        defer { gate.release(); s.desk.moveGate = nil; s.stop() }
        try await s.h.server.deleteAgent(worker)
        gate.release()
        try await eventuallyOnMain("the turn to record as failed", timeout: .seconds(30)) { s.record[1]?.state == .failed }
        #expect(s.record[1]?.model == "muse:meta/muse-spark-1.3", "the switch already happened and stays truthful")
        #expect(s.record[1]?.detail == OrchestratorText.limitUnmoved, "a fixed sanitized reason, never the turn's words")
        #expect(!(s.record.updates.map(\.text).joined().contains("Individual quota reached")), "the notice never reaches the lead")
        #expect(!((try? String(contentsOf: museLog, encoding: .utf8)) ?? "").contains("you now run on"), "zero continuation")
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

    @Test func reconcileOnlyUncoveredWorkAcrossTicksAndHandoff() async throws {
        let s = try await Setup()
        defer { s.stop() }
        // Hold the lead while both concurrent results arrive: one batch, not two assumed deliveries.
        try await s.mailStatus(.working)
        try await s.dispatch(.init(title: "A", brief: "Say hello"), .init(title: "B", brief: "Say hello"),
                             .init(title: "Unrelated", brief: "stall"))
        try await s.runs(3)
        let pinned = try git(["rev-parse", "HEAD"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        for work in 1...2 {
            try await s.finishes(work)
            try await s.settled(work, .inReview)
            let thread = try #require(s.thread(work))
            let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: work)
            s.desk.pullRequestSeen(thread.id, ThreadPullRequest(ref: ref, state: .open, headRefOid: work == 1 ? pinned : "head2"))
            try await eventuallyOnMain("PR linked") { s.record[work]?.pullRequest?.number == work }
        }
        let original = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        _ = try git(["commit", "--allow-empty", "-qm", "unpublished"], in: original)
        let ahead = try git(["rev-parse", "HEAD"], in: original)
        #expect(ahead.trimmingCharacters(in: .whitespacesAndNewlines) != pinned)
        try await s.dispatch(.init(title: "Review A", brief: "stall", reviews: 1))
        try await s.runs(4)
        try await eventuallyOnMain("review started") { s.record[4]?.brief == nil }
        let checkout = URL(fileURLWithPath: try #require(s.thread(4)?.worktreePath))
        #expect(try git(["rev-parse", "HEAD"], in: checkout).trimmingCharacters(in: .whitespacesAndNewlines) == pinned)
        #expect(try git(["rev-parse", "HEAD"], in: original) == ahead)
        #expect(throws: GitWorktree.Failure.self) { try GitWorktree.verifyReviewHead(worktree: original.path, expected: pinned) }
        let board = try await s.desk.perform(.status(work: nil), from: s.lead)
        #expect(board.contains("W1 A | reviewing"))
        #expect(board.contains("W2 B | awaitingReview"))
        await s.desk.tick()
        #expect(s.record[2]?.reminded == false)
        #expect(s.record.updates.count == 2)
        try await s.mailStatus(.done)
        let batch = try await s.news("finished a turn")
        #expect(batch.contains("W1") && batch.contains("W2"))
        try await eventuallyOnMain("news accepted and lead rested") {
            s.record.updates.isEmpty && s.h.server.queue.sync {
                s.h.server.rpcThread(forAgent: s.lead)?.canRecoverCheckpoint() == true
            }
        }
        await s.desk.tick()
        await s.desk.tick()
        let message = try await s.news("Unattended work")
        #expect(message.contains("W2 B") && !message.contains("W1 A"))
        try await eventuallyOnMain("reminder saved") { s.record[2]?.reminded == true }
        try await s.updateHost {}
        await s.desk.tick()
        #expect(s.record.awaitingAttention.isEmpty)
        let box = Unchecked(value: s.mail)
        #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 2)
        var head = "head2"
        s.h.server.servePullRequestLinks(.init(closeOnMerge: { false }, lookup: { _ in
            ThreadPullRequest(ref: ref, state: .open, headRefOid: head)
        }, removeWorktreeAgent: { _ in nil }))
        _ = try await s.desk.perform(.review(work: 2, head: "head2", action: .verifying, evidence: "Running suite"), from: s.lead)
        #expect(s.record[2]?.reviewMark?.action == .verifying)
        let thread = try #require(s.thread(2))
        head = "next"
        await s.h.server.pullRequestLinks?.refresh(thread.id)
        try await eventuallyOnMain("mark revoked") { s.record[2]?.reviewMark == nil }
        await #expect(throws: OrchestratorRefusal.self) {
            try await s.desk.perform(.review(work: 2, head: "head2", action: .readyToMerge, evidence: "Old suite"), from: s.lead)
        }
    }

    @Test func unacknowledgedNewsSurvivesReconnectAndAcceptedReplayIsNotSentTwice() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Investigate", brief: "Say hello", kind: .research))
        try await s.finishes(1)
        let box = Unchecked(value: s.mail)
        guard case .message(let lost, let firstText, .task) = try await blocking({ try box.value.readReply(timeout: .seconds(30)) }) else {
            Issue.record("missing delivery"); return
        }
        let pending = s.record.updates
        let operation = try #require(pending.first?.deliveryID)
        var outbox = s.record
        let wake = try #require(OrchestratorWake.reserve(&outbox, reconcile: false, newID: UUID()))
        let expected = try #require(wake.report)
        #expect(firstText == expected.text)
        let worker = try #require(s.thread(1)?.id)
        #expect(expected.batch.id == operation)
        #expect(s.h.server.queue.sync { s.h.server.rpcThread(forAgent: s.lead)?.dispatches.isEmpty == true })
        s.mail.closeConnection()
        let replacement = try ExtensionClient(path: s.h.socketPath)
        defer { replacement.closeConnection() }
        try replacement.send(.helloAgent(agentID: s.lead))
        try replacement.send(.peerMessageReceived(agentID: s.lead, deliveryID: lost))
        try await s.updateHost {}
        let receiver = Unchecked(value: replacement)
        guard case .message(let second, let retryText, .task) = try await blocking({ try receiver.value.readReply(timeout: .seconds(30)) }) else {
            Issue.record("no retry after reconnect"); return
        }
        #expect(second != lost)
        #expect(retryText == firstText)
        #expect(s.record.updates == pending)
        let preparing = Locked<(() -> Void)?>(nil)
        let server = s.h.server, agent = s.lead
        try await server.enqueue { @Sendable in
            server.rpcThread(forAgent: agent)?.beforePrompt = { send in preparing.withValue { $0 = send } }
        }
        try replacement.send(.peerMessageReceived(agentID: s.lead, deliveryID: second))
        try await eventuallyOnMain("extension received, thread not admitted") { preparing.current != nil }
        #expect(s.record.updates == pending)
        try await server.enqueue { @Sendable in
            let thread = try #require(server.rpcThread(forAgent: agent))
            #expect(!wake.survived(in: thread))
            let dispatches = thread.dispatches
            #expect(dispatches.map(\.id) == [operation])
            #expect(dispatches.first?.workReportBatch == expected.batch)
            preparing.current?()
        }
        try await eventuallyOnMain("tracked input accepted") { s.record.updates.isEmpty }
        try await eventuallyOnMain("receipt in transcript") {
            server.queue.sync { server.rpcThread(forAgent: agent).map { wake.survived(in: $0) } == true }
        }
        try replacement.send(.peerMessageReceived(agentID: s.lead, deliveryID: second))
        // Crash window: transcript survived but state.json still contains the offered batch.
        let lead = s.lead
        try await s.updateHost {
            try await s.h.server.commitStateOffQueue { state in
                if let i = state.agents.firstIndex(where: { $0.id == lead }) { state.agents[i].orchestrator?.updates = pending }
            }
        }
        try await eventuallyOnMain("replay reconciled") { s.record.updates.isEmpty }
        #expect((try? await blocking({ try receiver.value.readReply(timeout: .milliseconds(300)) })) == nil)
        guard case .snapshot(let saved) = try await s.h.server.nativeThread(agentID: lead, request: .snapshot()) else {
            Issue.record("Missing lead transcript"); return
        }
        let rows = saved.messages.filter { $0.operationID == operation }
        #expect(rows.count == 1)
        #expect(rows.first?.workReportBatch == expected.batch)
        let reports = saved.messages.flatMap(\.workReports)
        #expect(reports == expected.batch.reports(in: firstText))
        #expect(reports.count == 1)
        #expect(reports.first?.id == OrchestratorText.reportID(operation: operation, work: 1))
        #expect(reports.first?.threadID == worker)
    }

    @Test func firstOfflinePollRetriesWithinBudgetAndRevokesStaleReadiness() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.mailStatus(.working)
        try await s.dispatch(.init(title: "A", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 10)
        var link = ThreadPullRequest(ref: ref, state: .open, headRefOid: "abc")
        link.checks = .absent
        var offline = true
        let calls = Locked(0)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == worker.worktreePath else { return nil }
            calls.withValue { $0 += 1 }
            if offline { throw URLError(.notConnectedToInternet) }
            return link
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        #expect(links.links[worker.id] == nil)
        offline = false
        await links.poll()
        try await eventuallyOnMain("found after transient error") { s.record[1]?.pullRequest?.head == "abc" }
        _ = try await s.desk.perform(.review(work: 1, head: "abc", action: .readyToMerge,
                                            evidence: "Passed local suite", proof: .local), from: s.lead)
        #expect(s.record.reviewStage(for: 1, agents: []) == .readyToMerge)
        offline = true
        await links.poll()
        try await eventuallyOnMain("stale readiness cleared") { s.record[1]?.reviewMark == nil }
        #expect(s.record[1]?.pullRequest?.checks == nil)
        links.forget(worker.id)
        calls.withValue { $0 = 0 }
        for _ in 0..<7 { await links.poll() }
        #expect(calls.withValue { $0 } == 4)
    }

    @Test func anOrdinaryThreadCannotDispatch() async throws {
        let s = try await Setup()
        defer { s.stop() }
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.dispatch(work: [.init(title: "x", brief: "y")]), from: AgentID()) }
    }
}
