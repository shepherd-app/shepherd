import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdSidebar
import ShepherdTestSupport

private final class OrchestratorStageGate: @unchecked Sendable {
    private let entered = Gate()
    private let opened = Gate()

    func pause() async {
        entered.open()
        await opened.wait()
    }

    func waitUntilEntered() async -> Bool {
        do {
            try await bounded("fallback checkpoint", timeout: .seconds(20)) { await self.entered.wait() }
            return true
        } catch {
            return false
        }
    }

    func open() { opened.open() }
}

/// An Orchestrator's work on real threads, a stub pi and a scratch repository: started at once on branches of their own, told
/// back to the lead, closed by a merge, moved off a limited provider, and stopped.
@Suite("Orchestrator desk", .mainActorExclusive)
@MainActor
struct OrchestratorDeskTests {
    private static let quotaNotice = "Individual quota reached.\nPlease upgrade your subscription to increase your limits.\nResets in 1 hour."

    @MainActor final class Setup {
        var h: ScratchServer
        let root: URL
        let repo: URL
        let lead = AgentID()
        let mail: ExtensionClient
        /// Read from the server, never held: a desk the host let go of must not go on hearing threads.
        var desk: OrchestratorDesk { h.server.orchestratorDesk! }
        let hosting: ThreadHosting
        private let catalog: SessionServer.ModelCatalog
        private var reporters: [Int: ExtensionClient] = [:]

        init(modelCatalog: SessionServer.ModelCatalog? = nil, isolatedPi: Bool = false, environment: [String: String] = [:],
             seed: (inout OrchestratorLead, SpaceID) throws -> Void = { _, _ in }) async throws {
            try StubPi.installAsEngine()
            catalog = modelCatalog ?? { ScratchServer.standInModels }
            var childEnvironment = environment
            if childEnvironment["STUB_PI_MODEL"] == nil {
                childEnvironment["STUB_PI_MODEL"] = #"{"provider":"stub","id":"model-a"}"#
            }
            if childEnvironment["STUB_PI_MODEL_APIS"] == nil {
                childEnvironment["STUB_PI_MODEL_APIS"] = #"{"stub/model-a":"stub-api","stub/model-b":"stub-api"}"#
            }
            if isolatedPi || modelCatalog != nil {
                let dir = try makeScratchDirectory("srv")
                let pi = isolatedPi ? PiSetup(engine: PiSetup.app.engine, home: dir.appendingPathComponent("pi"), userHome: dir.path) : .app
                h = try ScratchServer(dir: dir, modelCatalog: catalog, pi: pi)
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
            }, launch: {
                var settings = AgentLaunchSettings()
                settings.childEnvironment = childEnvironment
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

        /// A cold restart over the same state file: processes are gone, the record stays.
        func restart() throws {
            reporters.values.forEach { $0.closeConnection() }
            reporters.removeAll()
            let dir = h.dir, pi = h.server.pi
            h.stop(keepFiles: true)
            h = try ScratchServer(dir: dir, modelCatalog: catalog, pi: pi)
            h.server.serveThreads(hosting)
            h.server.serveOrchestrators(hosting)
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

        /// W`work`'s checkout, once it exists.
        func checkout(_ work: Int) async throws -> URL {
            try await runs(work)
            let checkout = URL(fileURLWithPath: try #require(thread(work)?.worktreePath))
            try await eventuallyOnMain("W\(work)'s checkout", timeout: .seconds(30)) {
                FileManager.default.fileExists(atPath: checkout.appendingPathComponent(".git").path)
            }
            return checkout
        }

        /// Commits `text` as `name` in W`work`'s checkout.
        func commitFile(_ name: String, _ text: String, in work: Int) async throws {
            let checkout = try await checkout(work)
            try text.write(to: checkout.appendingPathComponent(name), atomically: true, encoding: .utf8)
            _ = try git(["add", name], in: checkout)
            _ = try git(["commit", "-qm", name], in: checkout)
        }

        /// Lets a "hold-settle" turn end: whatever it did already landed.
        func release(_ work: Int) async throws {
            let checkout = try await checkout(work)
            try Data().write(to: checkout.appendingPathComponent("settle"))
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

        /// Ack everything pending for the lead until its tell is acknowledged. A resolve that arrives while the lead's
        /// thread is still coming up misses its ack and retries; without these acks the tell holds the desk's telling
        /// gate and a later tell is dropped.
        func quietLead() async throws {
            let deadline = ContinuousClock.now + .seconds(30)
            while !record.updates.isEmpty, ContinuousClock.now < deadline {
                let box = Unchecked(value: mail)
                while let reply = try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) }) {
                    if case .message(let id, _, _) = reply {
                        try mail.send(.peerMessageReceived(agentID: lead, deliveryID: id))
                    }
                }
            }
            try #require(record.updates.isEmpty, "tell never acknowledged")
        }

        /// For a scratch prompt with a specific terminal reply, wait for that exact text before reporting `.done`.
        /// Orchestrator opening prompts carry extra instructions after the brief, so these cases must not settle on a prior reply.
        func finishes(_ work: Int, assistantText: String) async throws {
            try await runs(work)
            let id = try #require(record[work]?.threadID)
            let server = h.server
            try await eventually("W\(work)'s exact assistant reply", timeout: .seconds(30)) { @Sendable in
                guard case .snapshot(let snapshot) = try? await server.nativeThread(agentID: id, request: .snapshot()),
                      !snapshot.running,
                      let message = snapshot.messages.last(where: { $0.role == "assistant" }) else { return false }
                return message.blocks.filter { $0.kind == .text }.map(\.text).joined(separator: "\n") == assistantText
            }
            try reporters[work]?.send(.setAgentStatus(agentID: id, status: .done))
        }

        /// A later turn needs a fresh queued prompt: `finishes` above is for the opening turn and only reports its status.
        func finishesNextTurn(_ work: Int, text: String) async throws {
            try await runs(work)
            let id = try #require(record[work]?.threadID)
            let server = h.server
            let before = try #require(try await server.nativeThread(agentID: id, request: .snapshot()).snapshotValue)
            let sequence = try #require(await server.currentTurnSequence(id))
            let operationID = UUID()
            let response = try await server.nativeThread(agentID: id, request: .send(
                expectedSessionID: before.piSessionID, generation: before.generation, operationID: operationID,
                text: text, delivery: .followUp))
            #expect(response == .accepted(operationID: operationID))
            try await eventually("W\(work)'s next turn to settle", timeout: .seconds(30)) { @Sendable in
                guard let current = await server.currentTurnSequence(id), current > sequence,
                      case .snapshot(let snapshot) = try? await server.nativeThread(agentID: id, request: .snapshot()) else { return false }
                return !snapshot.running
            }
            try status(work, .done)
        }

        func mailStatus(_ status: AgentStatus) async throws {
            try mail.send(.setAgentStatus(agentID: lead, status: status))
            try await eventuallyOnMain("lead status") { self.h.server.state.agents.first { $0.id == self.lead }?.status == status }
        }

        func status(_ work: Int, _ status: AgentStatus) throws {
            guard let id = record[work]?.threadID, let reporter = reporters[work] else {
                throw OrchestratorRefusal("W\(work) has no status reporter.")
            }
            try reporter.send(.setAgentStatus(agentID: id, status: status))
        }

        func stop(keepFiles: Bool = false) {
            stopServer(keepFiles: keepFiles)
            if !keepFiles { try? FileManager.default.removeItem(at: root) }
        }

        /// Stop connections and the server but keep the repo: a restarted server under test
        /// must still be able to create threads. The caller owns `root` afterwards.
        func stopServer(keepFiles: Bool = false) {
            reporters.values.forEach { $0.closeConnection() }
            mail.closeConnection()
            h.stop(keepFiles: keepFiles)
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

        /// A state edit that retries while background saves (ticker, tells) contend. Bounded.
        func commitRetrying(_ edit: @escaping @Sendable (inout ShepherdState) throws -> Void) async throws {
            var lastError: Error = OrchestratorRefusal("state edit failed")
            for _ in 0..<20 {
                do {
                    try await h.server.commitStateOffQueue(edit)
                    return
                } catch SessionServerError.persistFailed(let reason) {
                    lastError = SessionServerError.persistFailed(reason)
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            throw lastError
        }
    }

    @Test func neonEffortSuffixRefusedBeforeWorkerCreation() async throws {
        let s = try await Setup(isolatedPi: true)
        defer { s.stop() }
        let server = s.h.server
        let root = s.root.appendingPathComponent("runtimes")
        let stub = try StubAgy(installedIn: root, acp: ["primaryModel": "gemini-4-neon"])
        let discovery = AntigravityDiscovery(runtimes: HarnessRuntimeStore(root: root), loginPath: { "/usr/bin:/bin" }, verify: { _ in })
        server.harnessOffer.antigravity = discovery
        _ = server.harnessOffer.set(["antigravity": true])
        server.harnesses[.antigravity] = AntigravityHarness(home: s.h.dir.appendingPathComponent("antigravity"),
                                                           discovery: discovery, catalog: AntigravityModelCache())
        let neon = "antigravity:google/gemini-4-neon"
        try await s.dispatch(.init(title: "Unknown model", brief: "Check the fixture", model: neon + "-high"))
        try await s.settled(1, .failed)
        let status = try await s.desk.perform(.status(work: 1), from: s.lead)
        let reason = "Antigravity doesn’t offer google/gemini-4-neon-high. Available IDs include "
            + "antigravity:google/gemini-4-neon, antigravity:google/gemini-flash. "
            + "Use orchestrator_models to check exact IDs before dispatching."
        #expect(s.record[1]?.detail == reason)
        #expect(status.contains(reason))
        #expect(s.record[1]?.threadID == nil)
        #expect(server.state.agents.map(\.id) == [s.lead])
        #expect(stub.launches().filter { $0.argv == ["acp"] }.count == 1)
        #expect(!stub.received().contains { $0.contains("session/prompt") })

        let match = try await server.resolveLaunch(neon, thinking: .high)
        #expect(match.choice.qualified == neon && match.thinking == .high)
        await #expect(throws: LaunchInventory.Problem.unsupportedThinking) { try await server.resolveLaunch(neon, thinking: .max) }
        try stub.script(acp: ["signedOut": "yes"])
        await #expect(throws: LaunchInventory.Problem.noModels) { try await server.resolveLaunch(neon) }
        try stub.script(acp: ["probeFails": "yes"])
        try await s.dispatch(.init(title: "Unreadable catalog", brief: "Check discovery", model: neon))
        try await s.settled(2, .failed)
        #expect(s.record[2]?.detail == "Antigravity: " + LaunchInventory.Problem.checking.localizedDescription)
        #expect(server.state.agents.map(\.id) == [s.lead])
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
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"), .init(title: "Second", brief: "stall", after: ["First"]))
        // What follows starts only once the first has a commit: the stub holds its turn open until the
        // commit lands and the settle file releases it, so the turn end the desk hears is a real one.
        try await s.commitFile("first.txt", "first\n", in: 1)
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let first = try #require(s.thread(1)), path = try #require(first.worktreePath)
        try await eventuallyOnMain("the second to start without a merge", timeout: .seconds(30)) { s.thread(2) != nil }

        // Unpushed work keeps the thread, whatever GitHub says.
        try "work\n".write(to: checkout.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 7)
        s.desk.pullRequestSeen(first.id, ThreadPullRequest(ref: ref, state: .merged, headRefName: first.worktreeBranch ?? ""))
        try await s.settled(1, .merged)
        try await s.quietLead()
        #expect(!s.record.retirableThreads.contains(first.id), "the open follower still needs the checkout")
        #expect(try String(contentsOf: checkout.appendingPathComponent("a.txt"), encoding: .utf8) == "work\n")
        #expect(s.thread(1) != nil && FileManager.default.fileExists(atPath: path))
    }

    /// F1: what a branch started from is a commit, not a name — a base that moves away strands neither the work
    /// that started from it nor what follows it.
    @Test func aCommittedFollowerReleasesWhenItsBaseMovesAway() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Root", brief: "tools:0 hold-settle"),
                             .init(title: "Middle", brief: "tools:0 hold-settle", after: ["Root"]),
                             .init(title: "Leaf", brief: "stall", after: ["Middle"]))
        try await s.commitFile("root.txt", "root\n", in: 1)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let rootBranch = try #require(s.record[1]?.branch)
        try await eventuallyOnMain("the middle's thread", timeout: .seconds(30)) { s.thread(2) != nil && s.record[2]?.brief == nil }
        _ = try git(["branch", "-m", rootBranch, rootBranch + "-moved"], in: s.repo)
        try await s.commitFile("middle.txt", "middle\n", in: 2)
        try await s.release(2)
        try await s.finishes(2)
        try await s.settled(2, .inReview)
        try await eventuallyOnMain("the leaf to start", timeout: .seconds(30)) { s.thread(3) != nil }
        #expect(s.thread(3)?.worktreeBase == s.record[2]?.branch)
    }

    /// F1: a base that moves backward must not release work that added nothing — the branch is still empty against
    /// what it started from, and the row says so.
    @Test func anEmptyFollowerStaysHeldWhenItsBaseMovesBackward() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Root", brief: "tools:0 hold-settle"),
                             .init(title: "Middle", brief: "tools:0 hold-settle", after: ["Root"]),
                             .init(title: "Leaf", brief: "stall", after: ["Middle"]))
        try await s.commitFile("root.txt", "root\n", in: 1)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        try await eventuallyOnMain("the middle's thread", timeout: .seconds(30)) { s.thread(2) != nil && s.record[2]?.brief == nil }
        let main = try git(["rev-parse", "main"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let rootCheckout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        _ = try git(["reset", "--hard", main], in: rootCheckout)
        try await s.release(2)
        try await s.finishes(2)
        try await s.settled(2, .inReview)
        try await eventuallyOnMain("the empty branch to say so", timeout: .seconds(30)) {
            s.record[2]?.detail == OrchestratorWork.noCommitsDetail
        }
        #expect(s.record[3]?.state == .waiting)
        #expect(s.thread(3) == nil)
    }

    /// Work after a merge starts from the project's base: there is no unmerged branch left to build on.
    @Test func aFollowerOfMergedWorkStartsFromTheProjectBase() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"))
        try await s.commitFile("first.txt", "first\n", in: 1)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let first = try #require(s.thread(1))
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 7)
        s.desk.pullRequestSeen(first.id, ThreadPullRequest(ref: ref, state: .merged, headRefName: first.worktreeBranch ?? ""))
        try await s.settled(1, .merged)
        try await s.dispatch(.init(title: "Second", brief: "stall", after: ["W1"]))
        try await s.runs(2)
        #expect(s.thread(2)?.worktreeBase == "main")
    }

    /// F2: verification anchors on the owned checkout, and the record follows a live rename — the follower builds
    /// on the new name.
    @Test func aFollowerBuildsOnTheLiveNameAfterARename() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"), .init(title: "Second", brief: "stall", after: ["First"]))
        try await s.commitFile("first.txt", "first\n", in: 1)
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        let renamed = try #require(s.record[1]?.branch) + "-renamed"
        _ = try git(["branch", "-m", renamed], in: checkout)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        try await eventuallyOnMain("the second to start", timeout: .seconds(30)) { s.thread(2) != nil }
        #expect(s.record[1]?.branch == renamed)
        #expect(s.thread(2)?.worktreeBase == renamed)
    }

    /// F3: a parent reset after verification holds its dependent instead of building on the wrong code, and says so.
    @Test func aParentResetAfterVerificationHoldsItsDependent() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"))
        try await s.commitFile("first.txt", "first\n", in: 1)
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let main = try git(["rev-parse", "main"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["reset", "--hard", main], in: checkout)
        try await s.dispatch(.init(title: "Second", brief: "stall", after: ["W1"]))
        try await eventuallyOnMain("the reset to hold the dependent", timeout: .seconds(30)) {
            s.record[1]?.detail.contains("no longer has the verified commit") == true
        }
        #expect(s.record[2]?.state == .waiting)
        #expect(s.thread(2) == nil)
    }

    /// F4: a pull-request head is evidence even for a branch with no local proof — including when the pull request
    /// itself has not changed.
    @Test func aPullRequestHeadReleasesAnEmptyBranch() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"), .init(title: "Second", brief: "stall", after: ["First"]))
        try await s.runs(1)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        #expect(s.thread(2) == nil)
        let oid = try git(["rev-parse", "HEAD"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 7)
        let first = try #require(s.thread(1))
        let seen = ThreadPullRequest(ref: ref, state: .open, headRefName: first.worktreeBranch ?? "", headRefOid: oid)
        s.desk.pullRequestSeen(first.id, seen)
        try await eventuallyOnMain("the head to release the dependent", timeout: .seconds(30)) { s.thread(2) != nil }
        #expect(s.record[1]?.pullRequest?.head == oid)
        #expect(s.record[1]?.detail.isEmpty == true)
        // Seen again with nothing changed: still evidence — what follows still starts.
        s.desk.pullRequestSeen(first.id, seen)
        try await s.dispatch(.init(title: "Third", brief: "stall", after: ["W1"]))
        try await eventuallyOnMain("the unchanged head to keep releasing", timeout: .seconds(30)) { s.thread(3) != nil }
    }

    /// A switch to unrelated history is not a rename: the recorded branch is still alive elsewhere, so nothing
    /// there releases what follows it.
    @Test func aSwitchToUnrelatedHistoryHoldsItsDependent() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"), .init(title: "Second", brief: "stall", after: ["First"]))
        try await s.commitFile("first.txt", "first\n", in: 1)
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        let branch = try #require(s.record[1]?.branch)
        _ = try git(["checkout", "--orphan", "side"], in: checkout)
        _ = try git(["commit", "-qm", "side"], in: checkout)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        try await eventuallyOnMain("the switch to say so", timeout: .seconds(30)) {
            s.record[1]?.detail == OrchestratorWork.offBranchDetail
        }
        #expect(s.record[1]?.branch == branch, "a switch does not reconcile the record")
        #expect(s.record[2]?.state == .waiting)
        #expect(s.thread(2) == nil)
    }

    /// A detached checkout is not on a branch of its own: it holds what follows it until it reattaches.
    @Test func aDetachedCheckoutHoldsItsDependent() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"), .init(title: "Second", brief: "stall", after: ["First"]))
        try await s.commitFile("first.txt", "first\n", in: 1)
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        _ = try git(["checkout", "--detach", "HEAD"], in: checkout)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        try await eventuallyOnMain("the detach to say so", timeout: .seconds(30)) {
            s.record[1]?.detail == OrchestratorWork.offBranchDetail
        }
        #expect(s.record[2]?.state == .waiting)
        #expect(s.thread(2) == nil)
    }

    /// A tag with a branch's name never shadows branch evidence: the follower still builds on the branch's commits.
    @Test func aSameNamedTagShadowsNeitherEvidenceNorCheckout() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"))
        try await s.commitFile("first.txt", "first\n", in: 1)
        let branch = try #require(s.record[1]?.branch)
        let tip = try git(["rev-parse", "refs/heads/\(branch)"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let main = try git(["rev-parse", "main"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["tag", branch, main], in: s.repo)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        try await s.dispatch(.init(title: "Second", brief: "stall", after: ["W1"]))
        try await eventuallyOnMain("the second to start", timeout: .seconds(30)) { s.thread(2) != nil }
        let second = try #require(s.record[2]?.branch)
        try await eventuallyOnMain("the second's branch", timeout: .seconds(30)) {
            (try? git(["show-ref", "--verify", "--quiet", "refs/heads/\(second)"], in: s.repo)) != nil
        }
        _ = try git(["merge-base", "--is-ancestor", tip, "refs/heads/\(second)"], in: s.repo)
    }

    /// A stale base is refused before anything is created: no hook runs, no branch appears, and nothing is cleaned.
    @Test func aStaleBaseIsRefusedBeforeAnythingIsCreated() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let hooks = s.repo.appendingPathComponent(".git/hooks")
        try "#!/bin/sh\necho ran >> \"\(s.repo.path)/hook.log\"\n"
            .write(to: hooks.appendingPathComponent("post-checkout"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hooks.appendingPathComponent("post-checkout").path)
        func hookRuns() throws -> Int {
            let log = s.repo.appendingPathComponent("hook.log")
            guard FileManager.default.fileExists(atPath: log.path) else { return 0 }
            return try String(contentsOf: log, encoding: .utf8).split(separator: "\n").count
        }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"))
        try await s.commitFile("first.txt", "first\n", in: 1)
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        #expect(try hookRuns() == 1, "creating a checkout runs its hooks")
        let main = try git(["rev-parse", "main"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["reset", "--hard", main], in: checkout)
        try await s.dispatch(.init(title: "Second", brief: "stall", after: ["W1"]))
        try await eventuallyOnMain("the reset to hold the dependent", timeout: .seconds(30)) {
            s.record[1]?.detail.contains("no longer has the verified commit") == true
        }
        #expect(try hookRuns() == 1, "refusing a base runs no hook and creates nothing to clean")
        let secondBranches = try git(["branch", "--list", "orchestrator/w2-*"], in: s.repo)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(secondBranches.isEmpty, "no branch was made for the refused start")
        #expect(s.record[2]?.state == .waiting)
        #expect(s.thread(2) == nil)
    }

    /// A base constrains the checkout: in a project without git metadata it refuses before
    /// anything is created, while work with no constraint still starts there.
    @Test func constrainedWorkRefusesInANonGitProjectWhilePlainWorkStarts() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let plain = s.root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        try "notes\n".write(to: plain.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        try await s.h.server.addSpace(Space(name: "Plain", path: plain.path))
        let creates = Locked(0)
        let create = try #require(s.h.server.onRemoteCreateAgent)
        s.h.server.onRemoteCreateAgent = { request, completion in
            creates.withValue { $0 += 1 }
            create(request, completion)
        }
        _ = try await s.desk.perform(.dispatch(work: [
            .init(title: "From the branch", brief: "stall", project: "Plain", baseBranch: "main"),
            .init(title: "Plain work", brief: "stall", project: "Plain"),
        ]), from: s.lead)
        try await eventuallyOnMain("the constrained work to refuse", timeout: .seconds(30)) {
            s.record[1]?.state == .failed
        }
        #expect(s.record[1]?.detail.contains("not a git checkout") == true)
        try await s.runs(2)
        #expect(creates.withValue { $0 } == 1, "only the unconstrained work was created")
    }

    /// Git metadata lost after verification holds the dependent before creation: no thread, no
    /// checkout, and the row says the project is not a git checkout.
    @Test func aDependentRefusesWhenItsProjectLosesGitAfterVerification() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"))
        try await s.commitFile("first.txt", "first\n", in: 1)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        #expect(s.record[1]?.verifiedCommit != nil, "the dependency verified before git was lost")
        try FileManager.default.removeItem(at: s.repo.appendingPathComponent(".git"))
        let creates = Locked(0)
        let create = try #require(s.h.server.onRemoteCreateAgent)
        s.h.server.onRemoteCreateAgent = { request, completion in
            creates.withValue { $0 += 1 }
            create(request, completion)
        }
        try await s.dispatch(.init(title: "Second", brief: "stall", after: ["W1"]))
        try await eventuallyOnMain("the dependent to refuse", timeout: .seconds(30)) {
            s.record[2]?.state == .failed
        }
        #expect(s.record[2]?.detail.contains("not a git checkout") == true)
        #expect(creates.withValue { $0 } == 0, "nothing was created from lost metadata")
    }

    /// A switch to another line plus deleting the original is not a rename: followers hold.
    @Test func aSwitchPlusDeleteOfTheOriginalHoldsItsDependent() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"), .init(title: "Second", brief: "stall", after: ["First"]))
        try await s.commitFile("first.txt", "first\n", in: 1)
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        let branch = try #require(s.record[1]?.branch)
        _ = try git(["checkout", "-b", "side"], in: checkout)
        try "side\n".write(to: checkout.appendingPathComponent("side.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "side.txt"], in: checkout)
        _ = try git(["commit", "-qm", "side"], in: checkout)
        _ = try git(["branch", "-D", branch], in: checkout)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        try await eventuallyOnMain("the uncertain line to hold", timeout: .seconds(30)) {
            s.record[1]?.detail == OrchestratorWork.unprovableDetail
        }
        #expect(s.record[1]?.verifiedCommit == nil)
        #expect(s.record[1]?.branch == branch, "an unproven line never reconciles the record")
        #expect(s.record[2]?.state == .waiting)
        #expect(s.thread(2) == nil)
    }

    /// A project removed before its work starts fails the work without ever running it:
    /// no thread, no checkout, no intermediate assignment.
    @Test func workForARemovedProjectFailsWithoutStarting() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let doomed = s.root.appendingPathComponent("doomed")
        try FileManager.default.createDirectory(at: doomed, withIntermediateDirectories: true)
        try await s.h.server.addSpace(Space(name: "Doomed", path: doomed.path))
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"),
                             .init(title: "Second", brief: "stall", project: "Doomed", after: ["First"]))
        try await s.commitFile("first.txt", "first\n", in: 1)
        let doomedID = try #require(s.h.server.state.spaces.first { $0.name == "Doomed" }?.id)
        try await s.h.server.deleteSpace(doomedID)
        let secondCreates = Locked(0)
        let create = try #require(s.h.server.onRemoteCreateAgent)
        s.h.server.onRemoteCreateAgent = { request, completion in
            if request.worktreeBranch?.contains("/w2-") == true { secondCreates.withValue { $0 += 1 } }
            create(request, completion)
        }
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        try await eventuallyOnMain("the orphaned work to fail", timeout: .seconds(30)) {
            s.record[2]?.state == .failed
        }
        #expect(s.record[2]?.detail.contains("was removed from Shepherd") == true)
        #expect(secondCreates.withValue { $0 } == 0, "nothing was created for a removed project")
    }

    /// An invalidated head is never restored from cache: not by ticks, not by an unchanged
    /// pull request — only a head the branch still contains releases again.
    @Test func anInvalidatedHeadIsNeverRestoredFromCache() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"))
        try await s.commitFile("first.txt", "first\n", in: 1)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let h1 = try #require(s.record[1]?.verifiedCommit)
        let first = try #require(s.thread(1))
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 7)
        let seen = ThreadPullRequest(ref: ref, state: .open, headRefName: first.worktreeBranch ?? "", headRefOid: h1)
        s.desk.pullRequestSeen(first.id, seen)
        try await eventuallyOnMain("the head to be recorded", timeout: .seconds(30)) {
            s.record[1]?.pullRequest?.head == h1
        }
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        let main = try git(["rev-parse", "main"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["reset", "--hard", main], in: checkout)
        try await s.dispatch(.init(title: "Second", brief: "stall", after: ["W1"]))
        try await eventuallyOnMain("the reset to invalidate", timeout: .seconds(30)) {
            s.record[1]?.detail.contains("no longer has the verified commit") == true
        }
        #expect(s.record[1]?.verifiedCommit == nil)
        // Any restore releases the follower into a start attempt, so attempts prove restores
        // even though a failed attempt invalidates again.
        let attempts = Locked(0)
        let create = try #require(s.h.server.onRemoteCreateAgent)
        s.h.server.onRemoteCreateAgent = { request, completion in
            if request.worktreeBranch?.contains("/w2-") == true { attempts.withValue { $0 += 1 } }
            create(request, completion)
        }
        await s.desk.tick()
        await s.desk.tick()
        s.desk.pullRequestSeen(first.id, seen)
        try await Task.sleep(for: .seconds(2))
        #expect(attempts.withValue { $0 } == 0, "ticks and an unchanged PR restore nothing")
        #expect(s.record[1]?.verifiedCommit == nil)
        #expect(s.record[2]?.state == .waiting)
        #expect(s.thread(2) == nil)
    }

    /// Real recovery releases exactly once: a new head the branch contains verifies on sight,
    /// and later ticks keep it without starting anything twice.
    @Test func aContainedNewHeadReleasesAfterInvalidation() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "tools:0 hold-settle"))
        try await s.commitFile("first.txt", "first\n", in: 1)
        try await s.release(1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let first = try #require(s.thread(1))
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        let main = try git(["rev-parse", "main"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try git(["reset", "--hard", main], in: checkout)
        try await s.dispatch(.init(title: "Second", brief: "stall", after: ["W1"]))
        try await eventuallyOnMain("the reset to invalidate", timeout: .seconds(30)) {
            s.record[1]?.detail.contains("no longer has the verified commit") == true
        }
        let secondCreates = Locked(0)
        let create = try #require(s.h.server.onRemoteCreateAgent)
        s.h.server.onRemoteCreateAgent = { request, completion in
            if request.worktreeBranch?.contains("/w2-") == true { secondCreates.withValue { $0 += 1 } }
            create(request, completion)
        }
        // Commit directly: commitFile would mark the thread working again, resurrecting
        // finished work into a turn that never ends.
        try "recovered\n".write(to: checkout.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "second.txt"], in: checkout)
        _ = try git(["commit", "-qm", "second"], in: checkout)
        let h2 = try git(["rev-parse", "HEAD"], in: checkout).trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 7)
        s.desk.pullRequestSeen(first.id, ThreadPullRequest(ref: ref, state: .open, headRefName: first.worktreeBranch ?? "", headRefOid: h2))
        try await eventuallyOnMain("recovery to release", timeout: .seconds(30)) { s.thread(2) != nil }
        #expect(s.record[1]?.verifiedCommit == h2)
        await s.desk.tick()
        await s.desk.tick()
        #expect(secondCreates.withValue { $0 } == 1, "the follower starts exactly once")
        #expect(s.record[1]?.verifiedCommit == h2, "ticks keep the recovered head")
    }

    @Test(arguments: ["receipt", "missing", "paste", "wrong", "changed", "early",
                      "merged", "mergedWrongOwner", "mergedNoProof", "mergedWrongPR", "mergedEarly", "mergedClipped"])
    func legacyReportRecoveryLeavesLeadAsleep(proof: String) async throws {
        let s = try await Setup(isolatedPi: true)
        defer { s.stop() }
        let merged = proof.hasPrefix("merged")
        let server = s.h.server
        let owner = try #require(server.state.agents.first { $0.id == s.lead })
        let thread = AgentID()
        let pane = LeafPane(cwd: s.repo.path, agentID: thread)
        let tab = Tab(spaceID: owner.spaceID, order: 1, layout: .leaf(pane))
        var worker = Agent(id: thread, name: "Read", spaceID: owner.spaceID, tabID: tab.id, paneID: pane.id)
        worker.startedBy = StartedBy(agentID: owner.id, agentTitle: "lead", at: 1, depth: 1)
        worker.startedBy?.orchestratorWork = proof == "mergedWrongOwner" ? 2 : 1
        worker.completedAt = 1000
        try await server.addAgent(worker, withTab: tab)
        var lead = OrchestratorLead()
        let now = Date(timeIntervalSince1970: 1)
        try lead.add(.init(title: "Read", brief: "Read", kind: merged ? .change : .research, spaceID: owner.spaceID), at: now)
        _ = lead.claim(1, thread: thread, branch: nil, at: now)
        _ = lead.started(1, thread: thread, model: nil)
        if merged {
            _ = lead.pullRequestSeen(thread, .init(number: 12, url: "https://example.com/12", merged: true), at: now)
        }
        let beforeCompletion = lead
        let reply = proof == "mergedClipped" ? String(repeating: "x", count: 7000) : "Done"
        lead.turnEnded(thread, text: reply, pullRequest: nil, at: now)
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        let report = try #require(wake.report)
        wake.acknowledgeNews(in: &lead)
        lead.work[0].reportedAt = nil
        if proof == "missing" { lead.work[0].reportReceipt = nil }
        if proof == "wrong" { lead.work[0].reportReceipt = UUID() }

        let session = owner.effectivePiSessionID, root = server.pi.sessionsRoot
        PiSessionFile.seedIfMissing(sessionID: session, cwd: s.repo.path, sessionsRoot: root)
        let file = try #require(PiSessionFile.file(sessionID: session, cwd: s.repo.path, sessionsRoot: root))
        let stamp = proof == "early" || proof == "mergedEarly" ? 999 : 1001
        let message: [String: Any] = ["role": "user", "timestamp": stamp, "content": report.text + (proof == "changed" ? "!" : "")]
        let row: [String: Any] = ["type": "message", "id": "m1", "parentId": NSNull(), "message": message]
        var data = try Data(contentsOf: file)
        data.append(10)
        data.append(try JSONSerialization.data(withJSONObject: row))
        data.append(10)
        try data.write(to: file)
        if proof != "paste" && proof != "mergedNoProof" {
            try server.originStore.reports(session).record(report.batch, operationID: wake.operation, entryID: "user:\(stamp)")
        }
        if merged {
            lead = beforeCompletion
            if proof == "mergedWrongPR" {
                lead.work[0].pullRequest = .init(number: 13, url: "https://example.com/13", merged: true)
            }
        }
        let saved = lead
        try await s.desk.change(owner.id) { current, _ in current = saved }
        if merged { try s.restart() }
        await s.desk.tick()
        await s.desk.tick()
        #expect(s.h.server.queue.sync { s.h.server.rpcThread(forAgent: owner.id) == nil })
        #expect(s.record.updates.isEmpty)
        if merged {
            #expect(s.record[1]?.pullRequest?.merged == true)
            #expect((s.record[1]?.awaitingMergedTurn == true) == (proof != "merged"))
        }
        if proof == "receipt" || proof == "missing" || proof == "merged" {
            #expect(s.record[1]?.reportedAt == now)
            #expect(s.record[1]?.reportReceipt == wake.operation)
            #expect(s.thread(1) == nil)
        } else {
            #expect(s.record[1]?.reportedAt == nil)
            #expect(s.thread(1)?.id == thread)
            if proof != "mergedWrongOwner" { #expect(s.record[1]?.retirementIssue != nil) }
        }
    }

    @Test func missingTakeoverReplyCannotAuthorizeRetirement() async throws {
        let s = try await Setup(isolatedPi: true)
        defer { s.stop() }
        try await s.mailStatus(.working)
        try await s.dispatch(.init(title: "Investigate", brief: "tools:0\nExact result", kind: .research))
        try await s.runs(1)
        try await s.settled(1, .working)
        try await s.updateHost {
            try await s.finishes(1)
            try await eventuallyOnMain("turn ended without a desk") { s.thread(1)?.status == .done }
        }
        try await s.settled(1, .done)
        #expect(s.record.updates.first?.kind == .needsYou)
        #expect(s.record[1]?.retirementIssue != nil)
        try await s.mailStatus(.done)
        _ = try await s.news("W1")
        try await eventuallyOnMain("warning delivered") { s.record.updates.isEmpty }
        try s.restart()
        await s.desk.tick()
        #expect(s.record[1]?.reportReceipt == nil)
        #expect(s.thread(1) != nil)
    }

    @Test(arguments: [false, true])
    func personalReplyNeverEntersResearchArchiveOrStatus(reopened: Bool) async throws {
        let s = try await Setup(isolatedPi: true)
        defer { s.stop() }
        try await s.mailStatus(.working)
        let brief = "tools:0\nOriginal findings " + String(repeating: "a", count: 7000)
        try await s.dispatch(.init(title: "Investigate", brief: brief, kind: .research))
        try await s.finishes(1)
        try await s.settled(1, .done)
        let worker = try #require(s.thread(1)?.id)
        try await eventuallyOnMain("original completion consumed") { s.thread(1)?.completionSeen == true }
        let original = try #require(s.record[1])
        let store = OrchestratorReports(root: s.h.dir, owner: s.lead, archive: try #require(original.reviewArchive))
        try store.verifyRetainedFindings(original)
        if reopened {
            // Even a pending assignment cannot authorize a different input on the same thread.
            try await s.desk.change(s.lead) { lead, now in try lead.resumed(1, at: now) }
        }
        let finished = Gate()
        s.desk.completionProcessed = { if $0 == worker { finished.open() } }
        try await s.finishesNextTurn(1, text: "tools:0\n" + String(repeating: "personal secret ", count: 600))
        try await bounded("private completion processed") { await finished.wait() }
        #expect(s.h.server.lastAssistantText(worker)?.contains("personal secret") == true)
        if reopened {
            #expect(s.record[1]?.reportReceipt == nil)
            #expect(s.record[1]?.retirementIssue != nil)
        } else {
            #expect(s.record[1] == original)
        }
        #expect(try store.page(work: original, number: 1, offset: 0).count == 1)
        let status = try await s.desk.perform(.status(work: 1), from: s.lead)
        #expect(!status.contains("personal secret"))
        let page = try await s.desk.perform(.status(work: 1, report: 1), from: s.lead)
        #expect(page.contains("Original findings") && !page.contains("personal secret"))
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.status(work: 1, report: 2), from: s.lead) }
    }

    @Test(arguments: [false, true])
    func longResearchSurvivesRetirementOrKeepsWorker(removeArchive: Bool) async throws {
        let s = try await Setup(isolatedPi: true)
        defer { s.stop() }
        try await s.mailStatus(.working)
        let brief = "tools:0\nFindings\n" + String(repeating: "a", count: 9000) + "middle evidence 💡" + String(repeating: "z", count: 7000)
        try await s.dispatch(.init(title: "Investigate", brief: brief, kind: .research))
        try await s.finishes(1)
        try await s.settled(1, .done)
        let worker = try #require(s.thread(1))
        #expect(s.record.updates.first?.text.contains("middle evidence") == false)
        let archive = try #require(s.record[1]?.reviewArchive)
        try await eventuallyOnMain("complete report available") {
            let store = OrchestratorReports(root: s.h.server.store.url.deletingLastPathComponent(), owner: s.lead, archive: archive)
            return s.record[1].flatMap { store.first(work: $0) } == 1
        }
        if removeArchive {
            let store = OrchestratorReports(root: s.h.server.store.url.deletingLastPathComponent(), owner: s.lead, archive: archive)
            try FileManager.default.removeItem(at: store.directory)
        }
        try await s.mailStatus(.done)
        _ = try await s.news("W1")
        if removeArchive {
            try await eventuallyOnMain("missing archive flagged") { s.record[1]?.retirementIssue != nil }
            #expect(s.thread(1)?.id == worker.id)
            return
        }
        try await eventuallyOnMain("research retired") { s.record[1]?.threadID == nil }
        try s.restart()
        let middle = try await s.desk.perform(.status(work: 1, report: 1, offset: 8192), from: s.lead)
        #expect(middle.contains("middle evidence 💡"))
    }

    @Test func aSettledThreadIsClosedWithItsCheckout() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Look into it", brief: "Say hello", kind: .research))
        try await s.finishes(1)
        try await s.settled(1, .done)
        let thread = try #require(s.thread(1)), path = try #require(thread.worktreePath)
        _ = try await s.desk.perform(.finish(work: 1, outcome: .done, note: "It was the cache"), from: s.lead)
        #expect(s.thread(1)?.id == thread.id && FileManager.default.fileExists(atPath: path))
        _ = try await s.news("W1")
        try await eventuallyOnMain("acknowledged research retired") {
            s.record[1]?.reportReceipt != nil && s.record[1]?.threadID == nil
        }
        #expect(!s.h.server.state.agents.contains { $0.id == thread.id })
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(s.record[1]?.state == .done && s.record[1]?.detail == "It was the cache", "its row stays")
    }

    /// Nightly 1471: a worker that ran the normal verification leaves ignored outputs WorkerOutputs refuses
    /// (`.build/check`, verify and pi-engine staging, locks, caches) — disposal alone is blocked. The settled
    /// thread still retires from the sidebar while the checkout, branch and every unknown file stay untouched
    /// and recoverable; the complete report, PR and review evidence stay readable across a restart, with the
    /// exact retained path and reason in lead history.
    @Test func aVerifyLayoutRetiresItsThreadAndKeepsItsCheckout() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try ".build/\n.swiftpm/\n".write(to: s.repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        try "// swift-tools-version: 6.0\n".write(to: s.repo.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
        _ = try git(["add", "."], in: s.repo)
        _ = try git(["commit", "-qm", "tracked inputs"], in: s.repo)
        func sidebarIDs() -> [SidebarRowID] {
            SidebarDerivation.lists(SidebarSource(local: s.h.server.state)).all.map(\.id)
        }
        let marker = "middle evidence 💡"
        let brief = "tools:0\nFindings\n" + String(repeating: "a", count: 8200) + marker + String(repeating: "z", count: 2000)
        try await s.dispatch(.init(title: "Ship it", brief: brief))
        let checkout = try await s.checkout(1)
        let workerID = try #require(s.record[1]?.threadID)
        #expect(sidebarIDs().contains(.local(workerID)), "the worker is in the sidebar while it works")
        // As scripts/verify.py and scripts/check.py leave them: results and locks under .build, staged
        // engine files, and the package workspace — all ignored, and beside them nothing WorkerOutputs
        // accepts, so disposal stays blocked while ownership still proves.
        let fm = FileManager.default
        let outputs = [
            (".build/CACHEDIR.TAG", "Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by (Swift Package Manager)."),
            (".build/workspace-state.json", #"{"version":6,"object":{"dependencies":[],"artifacts":[]}}"#),
            (".build/check/ShepherdCoreUnitTests.durations.json", #"{"tests":40}"#),
            (".build/check/ShepherdCoreUnitTests/run.log", "pass"),
            (".build/verify/lock", ""),
            (".build/in-use.lock", ""),
            (".build/pi-engine/Resources/pi-engine/manifest.json", "{}"),
            (".build/pi-engine/Helpers/node", "stub"),
            (".swiftpm/xcode/package.xcworkspace/contents.xcworkspacedata",
             #"<?xml version="1.0" encoding="UTF-8"?><Workspace version="1.0"><FileRef location="self:"></FileRef></Workspace>"#),
        ]
        for (relative, text) in outputs {
            let url = checkout.appendingPathComponent(relative)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let feature = worker.worktreeBranch ?? ""
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 1551)
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(ref: ref, state: .merged, headRefName: feature, headRefOid: "abc"))
        try await s.settled(1, .merged)
        try await s.quietLead()
        try await eventuallyOnMain("the settled thread to retire with its checkout kept") {
            s.record[1]?.threadID == nil
                && s.record[1]?.retirementIssue == "Checkout kept: Checkout changed or contains ignored files."
        }
        let record = try #require(s.record[1])
        #expect(!s.h.server.state.agents.contains { $0.id == workerID }, "the thread leaves the sidebar")
        #expect(!sidebarIDs().contains(.local(workerID)))
        #expect(sidebarIDs().contains(.local(s.lead)), "the lead stays")
        #expect(record.reportReceipt != nil && record.reportedAt != nil, "the report was acknowledged")
        #expect(record.pullRequest?.merged == true && record.pullRequest?.number == 1551, "PR evidence stays")
        #expect(record.retainedCheckoutPath == path, "lead history keeps the exact checkout path")
        #expect(fm.fileExists(atPath: path), "the checkout stays in place")
        #expect(try GitWorktree.identity(at: path).branch == feature, "the branch is untouched")
        #expect(try git(["worktree", "list", "--porcelain"], in: s.repo).contains(path), "the checkout stays registered")
        for (relative, text) in outputs {
            #expect(try String(contentsOf: checkout.appendingPathComponent(relative), encoding: .utf8) == text,
                    "unknown content survives: \(relative)")
        }
        let detail = try await s.desk.perform(.status(work: 1), from: s.lead)
        #expect(detail.contains(path) && detail.contains("Checkout kept"), "detail names the retained checkout")
        let board = try await s.desk.perform(.status(work: nil), from: s.lead)
        #expect(board.contains(path), "the board names the retained checkout")
        let page = try await s.desk.perform(.status(work: 1, report: 1, offset: 8192), from: s.lead)
        #expect(page.contains(marker), "the complete report stays readable")
        try s.restart()
        await s.desk.tick()
        #expect(s.record[1]?.threadID == nil, "retirement survives a restart")
        #expect(!s.h.server.state.agents.contains { $0.id == workerID })
        #expect(!sidebarIDs().contains(.local(workerID)))
        #expect(s.record[1]?.retainedCheckoutPath == path)
        #expect(s.record[1]?.retirementIssue == "Checkout kept: Checkout changed or contains ignored files.")
        for (relative, text) in outputs {
            #expect(try String(contentsOf: checkout.appendingPathComponent(relative), encoding: .utf8) == text,
                    "unknown content survives a restart: \(relative)")
        }
        let again = try await s.desk.perform(.status(work: 1, report: 1, offset: 8192), from: s.lead)
        #expect(again.contains(marker), "the complete report survives a restart")
        await s.desk.tick()
        #expect(s.record[1]?.threadID == nil, "no later pass resurrects or drops the row")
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

    @Test func repeatedIdenticalQuotaNoticesMoveThroughTheRealDeskAndNeverEnterLeadUpdates() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "anthropic/claude-sonnet", "meta/muse-spark-1.3"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        _ = try await s.desk.perform(.setFallbacks(models: ["anthropic/claude-sonnet", "meta/muse-spark-1.3"]), from: s.lead)
        try await s.dispatch(.init(title: "First repeated limit", brief: "quota-text"),
                             .init(title: "Second repeated limit", brief: "quota-text"))
        for work in 1...2 {
            try await s.finishes(work, assistantText: Self.quotaNotice)
            try await eventuallyOnMain("W\(work) to reconcile its actual switch despite failed delivery") {
                s.record[work]?.model == "anthropic/claude-sonnet" && s.record[work]?.state == .needsYou
            }
        }
        #expect(s.record.work.map(\.state) == [.needsYou, .needsYou])
        #expect(s.record.updates.allSatisfy { !$0.text.contains("Individual quota reached") })
        #expect(s.record.updates.allSatisfy { !$0.text.contains("Resets in 1 hour") })
    }

    @Test func thrownFallbackFailureLeavesOnlySanitizedLimitTextForTheLead() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "nope/model"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        let completions = Locked<[OrchestratorTurnCompletion]>([])
        let previousCompletion = s.h.server.onOrchestratorTurnCompleted
        s.h.server.onOrchestratorTurnCompleted = { id, completion in
            previousCompletion?(id, completion)
            completions.withValue { $0.append(completion) }
        }
        _ = try await s.desk.perform(.setFallbacks(models: ["nope/model"]), from: s.lead)
        try await s.dispatch(.init(title: "Rejected fallback", brief: "quota-text"))
        try await s.finishes(1, assistantText: Self.quotaNotice)
        try await eventuallyOnMain("the exact completion to reach the desk") { completions.current.count == 1 }
        #expect(completions.current.last?.assistantText == nil, "quota wording is not retained for lead reports")
        #expect(completions.current.last?.quotaExhaustion == true)
        #expect(completions.current.last?.failure == nil)
        try await s.settled(1, .needsYou)
        #expect(s.record[1]?.model == "stub/model-a")
        #expect(s.record[1]?.detail == "Its provider's quota was reached, and no approved fallback model could be started.")
        #expect(s.record.updates.allSatisfy { !$0.text.contains("Individual quota reached") })
        #expect(s.record.updates.allSatisfy { !$0.text.contains("Resets in 1 hour") })
    }

    @Test func recoveredQuotaProseIsReportedAsSuccessfulWork() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Recovered", brief: "recovered-quota-prose", kind: .research))
        try await s.finishes(1, assistantText: "Individual quota reached. I retried and the PR is up.")
        try await s.settled(1, .done)
        #expect(s.record[1]?.detail == "Individual quota reached. I retried and the PR is up.")
        #expect(s.record.updates.first?.text.contains("I retried and the PR is up") == true)
    }

    @Test func unrelatedTurnFailureDoesNotUseQuotaFallback() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "anthropic/claude-sonnet"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        _ = try await s.desk.perform(.setFallbacks(models: ["anthropic/claude-sonnet"]), from: s.lead)
        try await s.dispatch(.init(title: "Unrelated failure", brief: "provider-error"))
        try await s.runs(1)
        let worker = try #require(s.thread(1)?.worktreePath)
        try FileManager.default.createFile(atPath: URL(fileURLWithPath: worker).appendingPathComponent("fail-turn").path, contents: nil)
        try await s.finishes(1)
        try await s.settled(1, .failed)
        #expect(s.record[1]?.model == "stub/model-a")
        #expect(s.record[1]?.detail == "529 overloaded")
    }

    @Test func aNewTurnThatStartsAndSettlesDuringFallbackDiscoveryFencesTheOlderCompletion() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "anthropic/claude-sonnet"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        _ = try await s.desk.perform(.setFallbacks(models: ["anthropic/claude-sonnet"]), from: s.lead)
        let gate = OrchestratorStageGate()
        defer { gate.open() }
        s.desk.fallbackCheckpoint = { stage in
            if stage == .discovered { await gate.pause() }
        }
        try await s.dispatch(.init(title: "Discovery race", brief: "quota-text"))
        try await s.finishes(1, assistantText: Self.quotaNotice)
        #expect(await gate.waitUntilEntered())
        let worker = try #require(s.thread(1)?.id)
        let completions = Locked<[OrchestratorTurnCompletion]>([])
        let previousCompletion = s.h.server.onOrchestratorTurnCompleted
        s.h.server.onOrchestratorTurnCompleted = { id, completion in
            previousCompletion?(id, completion)
            if id == worker { completions.withValue { $0.append(completion) } }
        }
        let oldSequence = try #require(await s.h.server.currentTurnSequence(worker))
        let snapshot = try #require(try await s.h.server.nativeThread(agentID: worker, request: .snapshot()).snapshotValue)
        let newerID = UUID()
        let newer = try await s.h.server.nativeThread(agentID: worker, request: .send(
            expectedSessionID: snapshot.piSessionID, generation: snapshot.generation, operationID: newerID,
            text: "tools:0 newer-turn-settles", delivery: .followUp))
        #expect(newer == .accepted(operationID: newerID))
        try await eventuallyOnMain("the newer turn to settle during discovery", timeout: .seconds(30)) {
            s.h.server.queue.sync {
                guard let thread = s.h.server.rpcThread(forAgent: worker) else { return false }
                return thread.turnSequence > oldSequence && !thread.running
            }
        }
        try s.status(1, .done)
        do {
            try await eventuallyOnMain("the newer turn's exact completion to arrive") {
                completions.current.contains { $0.turnSequence != oldSequence && $0.assistantText == "Reply to tools:0 newer-turn-settles" }
            }
        } catch {
            let latest = try? await s.h.server.nativeThread(agentID: worker, request: .snapshot()).snapshotValue
            let text = latest?.messages.last(where: { $0.role == "assistant" })?.blocks.map(\.text).joined(separator: "\n") ?? "nil"
            let latestSequence = await s.h.server.currentTurnSequence(worker)
            Issue.record("New completion callback state: sequence=\(String(describing: latestSequence)), assistant=\(text), callbacks=\(String(describing: completions.current.map { ($0.turnSequence, $0.assistantText, $0.quotaExhaustion) }))")
            gate.open()
            throw error
        }
        gate.open()
        do {
            try await eventuallyOnMain("the newer completion to become the report") {
                s.record[1]?.detail == "Reply to tools:0 newer-turn-settles"
            }
        } catch {
            Issue.record("New completion reached callback but desk work is \(String(describing: s.record[1])); statuses=\(String(describing: completions.current.map { ($0.turnSequence, $0.assistantText, $0.quotaExhaustion, $0.failure?.message) }))")
            throw error
        }
        #expect(s.record[1]?.model == "stub/model-a", "the stale quota completion cannot switch models")
        #expect(s.record[1]?.state == .inReview)
    }

    @Test func stopAfterSwitchKeepsTheReconciledModelAndBlocksContinuation() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "anthropic/claude-sonnet"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        _ = try await s.desk.perform(.setFallbacks(models: ["anthropic/claude-sonnet"]), from: s.lead)
        let gate = OrchestratorStageGate()
        defer { gate.open() }
        s.desk.fallbackCheckpoint = { stage in
            if stage == .switched("anthropic/claude-sonnet") { await gate.pause() }
        }
        try await s.dispatch(.init(title: "Stop after switch", brief: "quota-text"))
        try await s.finishes(1, assistantText: Self.quotaNotice)
        #expect(await gate.waitUntilEntered())
        let worker = try #require(s.record[1]?.threadID)
        try await s.h.server.stopOrchestrator(s.lead)
        #expect(s.record[1]?.state == .stopped)
        #expect(s.record[1]?.model == "anthropic/claude-sonnet")
        gate.open()
        try await eventuallyOnMain("the stopped turn handler to return") {
            s.h.server.queue.sync { s.h.server.rpcThread(forAgent: worker)?.running == false }
        }
        let snapshot = try #require(try await s.h.server.nativeThread(agentID: worker, request: .snapshot()).snapshotValue)
        #expect(!snapshot.messages.contains(where: { message in message.blocks.contains(where: { $0.text.contains("you now run on anthropic/claude-sonnet") }) }))
        #expect(s.record[1]?.state == .stopped && s.record[1]?.model == "anthropic/claude-sonnet")
    }

    @Test func stopAtFallbackSuspensionBoundariesPreventsStaleEffects() async throws {
        let scenarios: [(OrchestratorFallbackCheckpoint, [String], String)] = [
            (.discovered, ["anthropic/claude-sonnet"], "stub/model-a"),
            (.beforeSwitch("anthropic/claude-sonnet"), ["anthropic/claude-sonnet"], "stub/model-a"),
            (.candidateFailed("nope/model"), ["nope/model", "anthropic/claude-sonnet"], "stub/model-a"),
            (.beforeDelivery("anthropic/claude-sonnet"), ["anthropic/claude-sonnet"], "anthropic/claude-sonnet")
        ]
        let catalog = ModelListing(models: ["stub/model-a", "nope/model", "anthropic/claude-sonnet"], defaultModel: "stub/model-a")

        for (checkpoint, fallbacks, expectedModel) in scenarios {
            do {
                let s = try await Setup(modelCatalog: { catalog })
                defer { s.stop() }
                _ = try await s.desk.perform(.setFallbacks(models: fallbacks), from: s.lead)
                let gate = OrchestratorStageGate()
                defer { gate.open() }
                s.desk.fallbackCheckpoint = { stage in
                    if stage == checkpoint { await gate.pause() }
                }
                try await s.dispatch(.init(title: "Stop at \(checkpoint)", brief: "quota-text"))
                try await s.finishes(1, assistantText: Self.quotaNotice)
                #expect(await gate.waitUntilEntered(), "fallback reached \(checkpoint)")

                try await s.h.server.stopOrchestrator(s.lead)
                gate.open()
                try await eventuallyOnMain("the stopped fallback handler to leave \(checkpoint)") {
                    s.record[1]?.state == .stopped
                }
                #expect(s.record[1]?.model == expectedModel,
                        "at \(checkpoint), only a completed model switch is reconciled (got \(s.record[1]?.model ?? "nil"))")
                let worker = try #require(s.record[1]?.threadID)
                let snapshot = try #require(try await s.h.server.nativeThread(agentID: worker, request: .snapshot()).snapshotValue)
                #expect(!snapshot.messages.contains(where: { message in message.blocks.contains(where: { $0.text.contains("you now run on anthropic/claude-sonnet") }) }))
            }
        }
    }

    @Test func removedFallbackAfterARejectedCandidateIsNotAttempted() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "nope/model", "anthropic/claude-sonnet"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        _ = try await s.desk.perform(.setFallbacks(models: ["nope/model", "anthropic/claude-sonnet"]), from: s.lead)
        let gate = OrchestratorStageGate()
        defer { gate.open() }
        s.desk.fallbackCheckpoint = { stage in
            if stage == .candidateFailed("nope/model") { await gate.pause() }
        }
        try await s.dispatch(.init(title: "Changed fallback", brief: "quota-text"))
        try await s.finishes(1, assistantText: Self.quotaNotice)
        #expect(await gate.waitUntilEntered())
        _ = try await s.desk.perform(.setFallbacks(models: []), from: s.lead)
        gate.open()
        try await s.settled(1, .needsYou)
        #expect(s.record[1]?.model == "stub/model-a")
        #expect(s.record[1]?.detail == "Its provider's quota was reached, and no approved fallback model could be started.")
        #expect(s.record.updates.allSatisfy { !$0.text.contains("Individual quota reached") })
    }

    @Test func fallbackApprovedDuringDiscoveryIsIncludedAfterLiveRediscovery() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "anthropic/claude-sonnet"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        let gate = OrchestratorStageGate()
        defer { gate.open() }
        s.desk.fallbackCheckpoint = { stage in
            if stage == .discovered { await gate.pause() }
        }
        try await s.dispatch(.init(title: "Live approval", brief: "quota-text"))
        try await s.finishes(1, assistantText: Self.quotaNotice)
        #expect(await gate.waitUntilEntered())
        _ = try await s.desk.perform(.setFallbacks(models: ["anthropic/claude-sonnet"]), from: s.lead)
        gate.open()
        try await eventuallyOnMain("the newly approved model to be attempted") {
            s.record[1]?.model == "anthropic/claude-sonnet" && s.record[1]?.state == .needsYou
        }
        #expect(s.record.updates.allSatisfy { !$0.text.contains("Individual quota reached") })
    }

    @Test func unrelatedLeadSaveDoesNotStrandQuotaFallbackOnTransientSwitchPermitDenial() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "anthropic/claude-sonnet"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        _ = try await s.desk.perform(.setFallbacks(models: ["anthropic/claude-sonnet"]), from: s.lead)
        let beforeSwitch = OrchestratorStageGate()
        let permitDenied = OrchestratorStageGate()
        let pendingSave = OrchestratorStageGate()
        defer { beforeSwitch.open(); permitDenied.open(); pendingSave.open() }
        let blockNextSave = Locked(true)
        s.desk.fallbackCheckpoint = { stage in
            if stage == .beforeSwitch("anthropic/claude-sonnet") { await beforeSwitch.pause() }
            if stage == .waitingForLeadSave("anthropic/claude-sonnet") { await permitDenied.pause() }
        }
        try await s.dispatch(.init(title: "Quota beside another save", brief: "quota-text"))
        try await s.finishes(1, assistantText: Self.quotaNotice)
        #expect(await beforeSwitch.waitUntilEntered())

        s.desk.leadSaveCheckpoint = { _ in
            let shouldPause = blockNextSave.withValue { shouldPause -> Bool in
                guard shouldPause else { return false }
                shouldPause = false
                return true
            }
            if shouldPause { await pendingSave.pause() }
        }
        let unrelated = Task { try await s.dispatch(.init(title: "Independent work", brief: "stall")) }
        #expect(await pendingSave.waitUntilEntered(), "an unrelated dispatch is holding a lead save")
        beforeSwitch.open()
        #expect(await permitDenied.waitUntilEntered(), "the fallback sees the transient switch-permit denial")
        #expect(s.record[1]?.state == .working && s.record[1]?.model == "stub/model-a")
        permitDenied.open()
        pendingSave.open()
        _ = try await unrelated.value
        try await eventuallyOnMain("quota work to retry the switch after the lead save settles", timeout: .seconds(40)) {
            s.record[1]?.model == "anthropic/claude-sonnet"
        }
        #expect(s.record[1]?.state != .needsYou || s.record[1]?.detail != OrchestratorText.limitUnmoved)
    }

    @Test func modelSwitchRechecksAuthorizationAtTheServerQueue() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "anthropic/claude-sonnet"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        defer { s.stop() }
        try await s.dispatch(.init(title: "Authorized switch", brief: "stall"))
        try await s.runs(1)
        let worker = try #require(s.record[1]?.threadID)
        let server = s.h.server
        try await eventually("the worker RPC session to be ready") { @Sendable in
            (try? await server.nativeThread(agentID: worker, request: .snapshot()).snapshotValue) != nil
        }
        let calls = Locked(0)
        do {
            try await s.h.server.setThreadModel(worker, to: "anthropic/claude-sonnet", authorization: {
                calls.withValue { $0 += 1; return $0 == 1 }
            })
            Issue.record("the server accepted a switch after its permit expired")
        } catch {}
        #expect(calls.current >= 2, "authorization is checked after the snapshot and at the server queue")
        #expect(s.thread(1)?.model == "stub/model-a")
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
        let workerID = try #require(s.thread(1)?.id)
        try worker.send(.helloAgent(agentID: workerID))
        try await s.finishes(1)
        try await eventuallyOnMain("the work to move", timeout: .seconds(40)) { s.record[1]?.model == "anthropic/claude-sonnet" }
        #expect(s.record[1]?.isPending == true, "the move waits for a turn on the new model")
        let box = Unchecked(value: worker)
        guard case .message(let deliveryID, let text, _) = try await blocking({ try box.value.readReply(timeout: .seconds(10)) }) else {
            Issue.record("the worker was not told to go on"); return
        }
        #expect(text.contains("you now run on anthropic/claude-sonnet"))
        try worker.send(.peerMessageReceived(agentID: workerID, deliveryID: deliveryID))
        try worker.send(.setAgentStatus(agentID: workerID, status: .working))
        try await s.settled(1, .working)
        #expect(s.record.updates.isEmpty, "the lead has nothing to do about it")
    }

    private struct StubHarness: AgentHarness {
        let id: AgentEngine
        let name: String
        let note = "Stub"
        let listed: [String]
        let logFile: URL?

        init(id: AgentEngine, name: String, models: [String], logFile: URL? = nil) {
            self.id = id
            self.name = name
            self.listed = models
            self.logFile = logFile
        }

        func models() -> ModelListing { ModelListing(models: listed, defaultModel: listed.first) }
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            var env: [String: String] = ["SHEPHERD_HARNESS_ENGINE": id.rawValue]
            if let logFile { env["STUB_PI_LOG"] = logFile.path }
            if let model = launch.model {
                let parts = model.split(separator: "/", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    env["STUB_PI_MODEL"] = #"{"provider":"\#(parts[0])","id":"\#(parts[1])"}"#
                    env["STUB_PI_MODEL_APIS"] = #"{"\#(model)":"stub-api"}"#
                }
            }
            return SessionCommand(argv: ["/usr/bin/env", "python3", StubPi.path], env: env)
        }
    }

    private struct FailingStartHarness: AgentHarness {
        let id: AgentEngine
        let name: String
        let note = "Scratch harness that exits before serving"
        let listed: [String]

        func models() -> ModelListing { ModelListing(models: listed, defaultModel: listed.first) }
        func runs(_ config: NewAgentConfig) -> Bool { true }
        func command(for agent: Agent, cwd: String, launch: AgentHarnessLaunch) throws -> SessionCommand {
            SessionCommand(argv: ["/usr/bin/false"], env: [:])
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
        let fallbackStages = Locked<[String]>([])
        s.desk.fallbackCheckpoint = { stage in
            let assignmentModel = s.record[1]?.model ?? "nil"
            let agent = s.thread(1)
            let threadModel = agent.map { ($0.engine ?? .pi).qualified($0.model ?? "nil") } ?? "missing"
            fallbackStages.withValue { $0.append("\(stage) [assignment=\(assignmentModel), thread=\(threadModel)]") }
        }

        // 1. Pi (anthropic) hits limit -> skips claude:anthropic/... (same provider) and switches to Muse (meta).
        try await s.dispatch(.init(title: "Cross harness", brief: "limit", model: piModel))
        try await s.runs(1)
        let w1InitialModel = s.record[1]?.model
        let w1LiveModel = await s.h.server.currentThreadModel(try #require(s.record[1]?.threadID))
        try await s.finishes(1)
        do {
            try await eventuallyOnMain("W1 to move from Pi to Muse", timeout: .seconds(40)) {
                s.record[1]?.model == "muse:meta/muse-spark-1.3" && s.thread(1)?.engine == .muse
            }
        } catch {
            let worker = s.record[1]?.threadID
            let server = s.h.server
            let live = await server.enqueueValue { @Sendable in
                guard let worker, let thread = server.rpcThread(forAgent: worker) else { return "thread missing" }
                return "servable=\(thread.isServable), running=\(thread.running), model=\(thread.model ?? "nil"), sequence=\(thread.turnSequence)"
            }
            Issue.record("W1 fallback state: \(String(describing: s.record[1])); initial=\(String(describing: w1InitialModel)); live-at-start=\(String(describing: w1LiveModel)); \(live); stages=\(fallbackStages.current); Muse stdin=\((try? String(contentsOf: museLog, encoding: .utf8)) ?? "<empty>")")
            throw error
        }
        #expect(fallbackStages.current.contains(where: { $0.hasPrefix("beforeSwitch(\"muse:meta/muse-spark-1.3\"") }))
        #expect(!fallbackStages.current.contains(where: { $0.contains("beforeSwitch(\"claude:anthropic/claude-opus-4-6\"") }),
                "same-provider Claude must be skipped while the live Pi model is Anthropic")
        do {
            try await eventuallyOnMain("Muse to receive continuation prompt", timeout: .seconds(30)) {
                ((try? String(contentsOf: museLog, encoding: .utf8)) ?? "").contains("you now run on muse:meta/muse-spark-1.3")
            }
        } catch {
            let worker = s.record[1]?.threadID
            let live = worker.map { id in
                s.h.server.queue.sync {
                    guard let thread = s.h.server.rpcThread(forAgent: id) else { return "thread missing" }
                    return "servable=\(thread.isServable), running=\(thread.running), sequence=\(thread.turnSequence)"
                }
            } ?? "no assignment"
            Issue.record("W1 after cross-harness switch: \(String(describing: s.record[1])); \(live); Muse stdin=\((try? String(contentsOf: museLog, encoding: .utf8)) ?? "<empty>")")
            throw error
        }

        // 2. Disable Muse so its saved fallback is now unavailable -> skips same provider AND unavailable Muse, switches to Antigravity (google).
        s.h.server.setHarnesses(["pi": true, "claude": true, "muse": false, "antigravity": true, "kestrel": false, "codex": false])
        try await s.dispatch(.init(title: "Skip unavailable", brief: "limit", model: piModel))
        try await s.runs(2)
        let w2InitialModel = s.record[2]?.model
        let w2LiveModel = await s.h.server.currentThreadModel(try #require(s.record[2]?.threadID))
        try await s.finishes(2)
        do {
            try await eventuallyOnMain("W2 to skip unavailable Muse and move to Antigravity", timeout: .seconds(40)) {
                s.record[2]?.model == "antigravity:google/gemini-4-neon-high" && s.thread(2)?.engine == .antigravity
            }
        } catch {
            let worker = s.record[2]?.threadID
            let server = s.h.server
            let live = await server.enqueueValue { @Sendable in
                guard let worker, let thread = server.rpcThread(forAgent: worker) else { return "thread missing" }
                return "servable=\(thread.isServable), running=\(thread.running), model=\(thread.model ?? "nil"), sequence=\(thread.turnSequence)"
            }
            Issue.record("W2 fallback state: \(String(describing: s.record[2])); initial=\(String(describing: w2InitialModel)); live-at-start=\(String(describing: w2LiveModel)); \(live); stages=\(fallbackStages.current); Antigravity stdin=\((try? String(contentsOf: agyLog, encoding: .utf8)) ?? "<empty>")")
            throw error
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

    @Test func failedCrossHarnessFallbackRestoresAndTriesNextApprovedModel() async throws {
        let piModel = "anthropic/claude-opus-4-5"
        let catalog = ModelListing(models: [piModel], defaultModel: piModel)
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true, environment: [
            "STUB_PI_MODEL": #"{"provider":"anthropic","id":"claude-opus-4-5"}"#,
            "STUB_PI_MODEL_APIS": #"{"anthropic/claude-opus-4-5":"stub-api"}"#,
        ])
        defer { s.stop() }
        let antigravityLog = s.root.appendingPathComponent("agy-after-failure.log")
        try configureMultiHarnesses(on: s, antigravityLog: antigravityLog)
        s.h.server.harnesses[.muse] = FailingStartHarness(
            id: .muse, name: "Muse", listed: ["meta/muse-spark-1.3"])
        s.h.server.setHarnesses(["pi": true, "muse": true, "antigravity": true,
                                 "kestrel": false, "claude": false, "codex": false])
        _ = try await s.desk.perform(.setFallbacks(models: [
            "muse:meta/muse-spark-1.3", "antigravity:google/gemini-4-neon-high",
        ]), from: s.lead)

        let failed = OrchestratorStageGate()
        defer { failed.open() }
        let stages = Locked<[OrchestratorFallbackCheckpoint]>([])
        s.desk.fallbackCheckpoint = { stage in
            stages.withValue { $0.append(stage) }
            if stage == .candidateFailed("muse:meta/muse-spark-1.3") { await failed.pause() }
        }
        try await s.dispatch(.init(title: "Restore after failed fallback", brief: "quota-text", model: piModel))
        try await s.runs(1)
        let worker = try #require(s.record[1]?.threadID)
        let oldGeneration = try #require(s.h.server.queue.sync { s.h.server.rpcThread(forAgent: worker)?.generation })
        try await s.finishes(1, assistantText: Self.quotaNotice)
        #expect(await failed.waitUntilEntered(), "the first fallback fails after the original engine restarts")

        // Remove the failed candidate while the fallback is suspended. The next attempt must use
        // the live approval set and rediscovered availability after the restore.
        _ = try await s.desk.perform(.setFallbacks(models: ["antigravity:google/gemini-4-neon-high"]), from: s.lead)
        failed.open()
        do {
            try await eventuallyOnMain("the remaining approved fallback to start", timeout: .seconds(60)) {
                s.record[1]?.model == "antigravity:google/gemini-4-neon-high" && s.thread(1)?.engine == .antigravity
            }
        } catch {
            let live = await s.h.server.currentOrchestratorRPCIdentity(worker)
            let actualModel = await s.h.server.currentThreadModel(worker)
            Issue.record("fallback stayed on \(s.record[1]?.model ?? "nil"); actual=\(actualModel ?? "nil"); state=\(String(describing: s.record[1]?.state)); detail=\(s.record[1]?.detail ?? ""); live=\(String(describing: live)); stages=\(stages.current)")
            throw error
        }
        try await eventually("the replacement RPC to receive the fallback continuation", timeout: .seconds(20)) { @Sendable in
            guard case .snapshot(let snapshot) = try? await s.h.server.nativeThread(agentID: worker, request: .snapshot()),
                  !snapshot.running else { return false }
            return snapshot.messages.contains { message in
                message.role == "user" && message.blocks.contains {
                    $0.text.contains("you now run on antigravity:google/gemini-4-neon-high")
                }
            }
        }
        try await s.settled(1, .inReview)
        let newGeneration = try #require(s.h.server.queue.sync { s.h.server.rpcThread(forAgent: worker)?.generation })
        #expect(newGeneration != oldGeneration, "a cross-harness switch starts a distinct RPC lifetime")
        #expect(stages.current.contains(.candidateFailed("muse:meta/muse-spark-1.3")))
        #expect(stages.current.contains(.beforeSwitch("antigravity:google/gemini-4-neon-high")))
        #expect(stages.current.contains(.switched("antigravity:google/gemini-4-neon-high")))

        // The first completion on the replacement RPC lifetime is handled as its own turn.
        #expect(s.record[1]?.detail != Self.quotaNotice, "the replacement lifetime's completion replaces the quota result")
        #expect(s.record.updates.allSatisfy { !$0.text.contains("Individual quota reached") })
    }

    @Test func earlyQuotaFallbackProgressSurvivesCreateCallbackReturn() async throws {
        let fallback = "anthropic/claude-sonnet"
        let catalog = ModelListing(models: ["stub/model-a", fallback], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog })
        let allowCallback = Gate(), callbackReady = Gate(), callbackReturned = Gate()
        let atDelivery = OrchestratorStageGate()
        defer {
            allowCallback.open()
            atDelivery.open()
            s.stop()
        }
        let server = s.h.server
        _ = try await s.desk.perform(.setFallbacks(models: [fallback]), from: s.lead)
        let create = Unchecked(value: try #require(server.onRemoteCreateAgent))
        let calls = Locked(0)
        let created = Locked(AgentID?.none)
        server.onRemoteCreateAgent = { request, completion in
            calls.withValue { $0 += 1 }
            let done = Unchecked(value: completion)
            create.value(request) { result in
                if case .success(let thread) = result { created.withValue { $0 = thread } }
                let answer = Unchecked(value: result)
                callbackReady.open()
                Task { @MainActor in
                    await allowCallback.wait()
                    done.value(answer.value)
                    callbackReturned.open()
                }
            }
        }
        s.desk.fallbackCheckpoint = { stage in
            if stage == .beforeDelivery(fallback) { await atDelivery.pause() }
        }

        try await s.dispatch(.init(title: "Quota before create callback", brief: "quota-text"))
        try await bounded("the created worker's callback to wait") { await callbackReady.wait() }
        let worker = try #require(created.withValue { $0 })
        try await s.runs(1)
        let workerClient = try ExtensionClient(path: s.h.socketPath)
        defer { workerClient.closeConnection() }
        try workerClient.send(.helloAgent(agentID: worker))
        try await s.finishes(1, assistantText: Self.quotaNotice)
        try await bounded("quota recovery to reach fallback delivery") { await atDelivery.waitUntilEntered() }
        #expect(s.record[1]?.threadID == worker)
        #expect(s.record[1]?.model == fallback, "quota recovery already owns the fallback model")
        #expect(await server.currentThreadModel(worker) == fallback)

        allowCallback.open()
        try await bounded("the late create callback to return") { await callbackReturned.wait() }
        #expect(calls.withValue { $0 } == 1)
        #expect(s.record[1]?.threadID == worker && s.record[1]?.model == fallback,
                "the create callback preserves same-thread fallback progress")
        #expect(await server.enqueueValue { @Sendable in server.rpcThread(forAgent: worker)?.stopRequested != true },
                "the create callback does not stop the worker while its fallback is pending")
        #expect(server.state.agents.count == 2, "the callback does not create another worker")

        atDelivery.open()
        let fallbackText = "you now run on \(fallback)"
        let box = Unchecked(value: workerClient)
        guard case .message(let deliveryID, let text, _) = try await blocking({
            try box.value.readReply(timeout: .seconds(10))
        }) else {
            Issue.record("the approved fallback continuation was not delivered")
            return
        }
        #expect(text.contains(fallbackText))
        try workerClient.send(.peerMessageReceived(agentID: worker, deliveryID: deliveryID))
        try workerClient.send(.setAgentStatus(agentID: worker, status: .working))
        try await s.settled(1, .working)
        #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil,
                "the progressed opening does not replay the fallback continuation")
        #expect(s.record[1]?.model == fallback && s.record[1]?.threadID == worker)
        #expect(calls.withValue { $0 } == 1 && server.state.agents.count == 2)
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

    @Test func stopResumeAndFreshInputCannotReleaseAnOrchestratorMessageQueuedWhileBusy() async throws {
        let catalog = ModelListing(models: ["meta/muse-spark-1.3"], defaultModel: "meta/muse-spark-1.3")
        let s = try await Setup(modelCatalog: { catalog }, isolatedPi: true)
        defer { s.stop() }
        try configureMultiHarnesses(on: s)
        s.h.server.setHarnesses(["pi": false, "muse": true, "antigravity": false, "kestrel": false, "claude": false, "codex": false])
        try await s.dispatch(.init(title: "Busy queue", brief: "wait", model: "muse:meta/muse-spark-1.3"))
        try await s.runs(1)
        let worker = try #require(s.thread(1)?.id)
        let server = s.h.server
        try await eventually("the worker RPC session to be ready") { @Sendable in
            (try? await server.nativeThread(agentID: worker, request: .snapshot()).snapshotValue) != nil
        }
        let before = try #require(try await s.h.server.nativeThread(agentID: worker, request: .snapshot()).snapshotValue)
        let stallID = UUID()
        let started = try await s.h.server.nativeThread(agentID: worker, request: .send(
            expectedSessionID: before.piSessionID, generation: before.generation, operationID: stallID,
            text: "stall", delivery: .followUp))
        #expect(started == .accepted(operationID: stallID))
        try await eventuallyOnMain("the worker run to be busy") {
            s.h.server.queue.sync { s.h.server.rpcThread(forAgent: worker)?.running == true }
        }

        let permit = try #require(s.desk.deliveryFence.permit(for: s.lead))
        let staleText = "stale orchestrator continuation"
        #expect(await s.h.server.pushMessage(toAgent: worker, text: staleText, wake: nil, authorizedBy: s.lead,
                                               authorization: s.desk.deliveryFence.authorization(for: permit)))
        try await eventually("the continuation to wait in the actual busy queue") { @Sendable in
            guard case .snapshot(let snapshot) = try? await server.nativeThread(agentID: worker, request: .snapshot()) else { return false }
            return snapshot.queue?.items.contains { $0.text == staleText } == true
        }

        try await s.h.server.stopOrchestrator(s.lead)
        try await s.h.server.resumeOrchestrator(s.lead)
        try await eventuallyOnMain("Stop to settle the busy worker") {
            s.h.server.queue.sync { s.h.server.rpcThread(forAgent: worker)?.running == false }
        }
        let afterStop = try #require(try await s.h.server.nativeThread(agentID: worker, request: .snapshot()).snapshotValue)
        _ = try await s.h.server.nativeThread(agentID: worker, request: .send(
            expectedSessionID: afterStop.piSessionID, generation: afterStop.generation, operationID: UUID(),
            text: "fresh-after-resume", delivery: .followUp))
        try await eventually("the fresh turn to finish and discard stale queued authority", timeout: .seconds(30)) { @Sendable in
            guard case .snapshot(let snapshot) = try? await server.nativeThread(agentID: worker, request: .snapshot()) else { return false }
            return !snapshot.running && snapshot.messages.contains(where: { message in message.blocks.contains(where: { $0.text.contains("fresh-after-resume") }) })
                && snapshot.queue?.items.contains { $0.text == staleText } == false
        }
        let final = try #require(try await s.h.server.nativeThread(agentID: worker, request: .snapshot()).snapshotValue)
        #expect(!final.messages.contains(where: { message in message.blocks.contains(where: { $0.text.contains(staleText) }) }))
    }

    @Test func revokedPeerAuthorizationIsCheckedAfterReceiptAndBeforeBusyQueueConsumption() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let pi = try await PiAgent.launch(on: h)
        let server = h.server
        let agentID = pi.agent.id
        _ = try await pi.ready()
        let receiver = try ExtensionClient(path: h.socketPath)
        defer { receiver.closeConnection() }
        try receiver.send(.helloAgent(agentID: pi.agent.id))

        try await eventually("peer connection registration") { @Sendable in
            await h.server.pushMessage(toAgent: pi.agent.id, text: "register peer receiver")
        }
        guard case .message(let registrationID, "register peer receiver", .task) = try receiver.readReply() else {
            Issue.record("The extension did not register")
            return
        }
        try receiver.send(.peerMessageReceived(agentID: pi.agent.id, deliveryID: registrationID))
        _ = try await pi.snapshot("the registration prompt to settle") { @Sendable in
            !$0.running && $0.messages.contains(where: { message in message.blocks.contains(where: { $0.text == "register peer receiver" }) })
        }

        let before = try await pi.snapshot()
        let runID = UUID()
        #expect(try await pi.send("tools:0 hold-settle", operationID: runID, from: before) == .accepted(operationID: runID))
        _ = try await pi.snapshot("the first turn to hold before settle") { @Sendable in
            $0.running && $0.provisional.contains { $0.role == "assistant" && $0.status == "stop" }
        }

        let approved = Locked(true)
        let staleText = "revoked peer continuation"
        #expect(await server.pushMessage(toAgent: agentID, text: staleText, wake: nil, authorizedBy: AgentID(), authorization: {
            approved.current
        }))
        guard case .message(let deliveryID, let text, .task) = try receiver.readReply() else {
            Issue.record("The continuation did not reach the peer")
            return
        }
        #expect(text == staleText)
        try receiver.send(.peerMessageReceived(agentID: pi.agent.id, deliveryID: deliveryID))
        _ = try await pi.snapshot("the received continuation to enter the busy queue") { @Sendable in
            $0.queue?.items.contains { $0.text == staleText } == true
        }

        approved.withValue { $0 = false }
        pi.releaseSettle()
        let final = try await pi.snapshot("the revoked continuation to leave the queue without dispatch") { @Sendable in
            !$0.running && $0.queue?.items.contains { $0.text == staleText } != true
        }
        #expect(!final.messages.contains(where: { message in message.blocks.contains(where: { $0.text.contains(staleText) }) }))
    }

    @Test func clearPastWorkDropsOnlySettledUnreferencedRows() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space(path: NSTemporaryDirectory())
        let now = Date()
        var lead = OrchestratorLead()
        let mergedWorker = Fixture.agent(in: space, name: "merged", status: .done)
        let doneWorker = Fixture.agent(in: space, name: "done", status: .done)
        let merged = try lead.add(.init(title: "Merged", brief: "Do it", spaceID: space.id), at: now)
        _ = lead.claim(merged, thread: mergedWorker.agent.id, branch: "merged", at: now)
        _ = lead.started(merged, thread: mergedWorker.agent.id, model: nil)
        lead.turnEnded(mergedWorker.agent.id, text: "Opened the pull request", pullRequest: nil, at: now)
        lead.pullRequestSeen(mergedWorker.agent.id, .init(number: 4, url: "u", merged: true), at: now)
        lead.updates.removeAll { $0.work == merged }
        let done = try lead.add(.init(title: "Done", brief: "Do it", kind: .research, spaceID: space.id), at: now)
        _ = lead.claim(done, thread: doneWorker.agent.id, branch: "done", at: now)
        _ = lead.started(done, thread: doneWorker.agent.id, model: nil)
        lead.turnEnded(doneWorker.agent.id, text: "Found it", pullRequest: nil, at: now)
        try lead.settle(done, .done, note: "", at: now)
        let open = try lead.add(.init(title: "Next", brief: "Do it", spaceID: space.id, after: [done]), at: now)
        // Stopped with every thread present: the desk's tick is a no-op, so only the clear mutates.
        lead.stopped = true
        var owner = Fixture.agent(in: space, name: "lead")
        owner.agent.orchestrator = lead
        // Clearing history touches only the lead's records: threads, checkouts and user files stay.
        let checkout = try makeScratchDirectory("kept-checkout")
        defer { try? FileManager.default.removeItem(at: checkout) }
        try "user work".write(to: checkout.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        var kept = Fixture.agent(in: space, name: "worker")
        kept.agent.worktreeBranch = "worker"
        kept.agent.worktreePath = checkout.path
        try await h.seed(Fixture.workspace([owner, mergedWorker, doneWorker, kept], space: space))
        // Served after the seed: nothing races the seeded state's broadcast.
        h.server.serveOrchestrators(ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head,
                                   worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        try await h.server.clearOrchestratorPastWork(owner.agent.id)
        let state = h.server.state
        #expect(state.agents.first { $0.id == owner.agent.id }?.orchestrator?.work.map(\.id) == [done, open])
        #expect(state.agents.first { $0.id == owner.agent.id }?.orchestrator?.clearedThreads == [mergedWorker.agent.id])
        #expect(try h.persisted().agents.first { $0.id == owner.agent.id }?.orchestrator?.work.map(\.id) == [done, open])
        #expect(state.agents.contains { $0.id == kept.agent.id })
        #expect(try String(contentsOf: checkout.appendingPathComponent("notes.txt"), encoding: .utf8) == "user work")
        await #expect(throws: OrchestratorRefusal.self, "only a lead clears") {
            try await h.server.clearOrchestratorPastWork(AgentID())
        }
    }

    @Test func clearPastWorkKeepsUnheardNewsUntilTheLeadHearsItExactlyOnce() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Old", brief: "Say hello", kind: .research))
        try await s.finishes(1)
        try await s.settled(1, .done)
        // This exercises manual clearing of a retained worker: only an ownership change still
        // retains the thread once its report lands, so the checkout is switched away (its dirty
        // user file proving clearing touches nothing). Clean workers retire as soon as the
        // report lands.
        let oldPath = try #require(s.thread(1)?.worktreePath)
        let notes = URL(fileURLWithPath: oldPath).appendingPathComponent("notes.txt")
        try "keep".write(to: notes, atomically: true, encoding: .utf8)
        _ = try git(["switch", "-qc", "feature/detour"], in: URL(fileURLWithPath: oldPath))
        let oldID = try #require(s.thread(1)?.id)
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == oldID })
            state.agents[index].worktreeBranch = "feature/detour"
        }
        #expect(try await s.news("W1").contains("Old"), "the heard row's report was delivered")
        try await eventuallyOnMain("Old heard") { s.record.updates.isEmpty }
        let oldThread = try #require(s.thread(1)?.id)
        // Hold the lead: the next report stays pending.
        try await s.mailStatus(.working)
        try await s.dispatch(.init(title: "New", brief: "Say hello", kind: .research))
        try await s.finishes(2)
        try await s.settled(2, .done)
        #expect(s.record.updates.map(\.work) == [2])
        // Clearing drops the heard row and keeps the unheard row with its news.
        try await s.h.server.clearOrchestratorPastWork(s.lead)
        #expect(s.record.work.map(\.id) == [2])
        #expect(s.record.updates.map(\.work) == [2])
        #expect(s.record.clearedThreads == [oldThread])
        #expect(try String(contentsOf: notes, encoding: .utf8) == "keep")
        // The lead rests, hears the report exactly once, and the row becomes eligible.
        let newThread = try #require(s.thread(2)?.id)
        try await s.mailStatus(.done)
        #expect(try await s.news("W2").contains("New"))
        try await eventuallyOnMain("New heard") { s.record.updates.isEmpty }
        let box = Unchecked(value: s.mail)
        #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil, "no duplicate delivery")
        guard case .snapshot(let saved) = try await s.h.server.nativeThread(agentID: s.lead, request: .snapshot()) else {
            Issue.record("Missing lead transcript"); return
        }
        #expect(saved.messages.flatMap(\.workReports).filter { $0.threadID == newThread }.count == 1)
        try await s.h.server.clearOrchestratorPastWork(s.lead)
        #expect(s.record.work.isEmpty, "eligible after acknowledgement")
    }

    @Test func stopClearAndResumeThroughTheServerPreservesParkedWorkAndEdges() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Old", brief: "Say hello", kind: .research))
        try await s.finishes(1)
        try await s.settled(1, .done)
        _ = try await s.news("W1")
        try await eventuallyOnMain("Old heard") { s.record.updates.isEmpty }
        try await s.dispatch(.init(title: "Runs", brief: "stall"), .init(title: "Waits", brief: "stall", after: ["Runs"]))
        try await s.runs(2)
        #expect(s.record[3]?.state == .waiting)
        let running = try #require(s.thread(2)?.id)
        try await s.h.server.stopOrchestrator(s.lead)
        try await eventuallyOnMain("the thread to stop", timeout: .seconds(30)) {
            s.h.server.queue.sync { s.h.server.rpcThread(forAgent: running)?.running == false }
        }
        try await s.h.server.clearOrchestratorPastWork(s.lead)
        #expect(s.record.work.map(\.id) == [2, 3], "parked Stop All rows stay")
        #expect(s.record[3]?.after == [2])
        let saved = try s.h.persisted()
        #expect(saved.agents.first { $0.id == s.lead }?.orchestrator?.work.map(\.id) == [2, 3])
        #expect(saved.agents.first { $0.id == s.lead }?.orchestrator?[3]?.after == [2])
        try await s.h.server.resumeOrchestrator(s.lead)
        #expect(try await s.news("resumed").contains("W2 Runs"), "the lead takes up what was interrupted")
        #expect(s.record[3]?.state == .waiting, "what never started is back in line behind it")
        #expect(s.record[3]?.after == [2])
        #expect(s.record.work.map(\.id) == [2, 3], "the cleared row stays gone")
    }

    @Test func markReportSeenAcknowledgesOnlyTheConsumedTurn() async throws {
        let h = try ScratchServer.fresh()
        defer { h.stop() }
        let space = Fixture.space(path: NSTemporaryDirectory())
        // The desk only hears statuses for a bound live session; the worker's pane has one.
        let live = try await h.shell("sleep 30")
        let now = Date()
        var lead = OrchestratorLead()
        let id = try lead.add(.init(title: "Work", brief: "Do it", spaceID: space.id), at: now)
        var worker = Fixture.agent(in: space, name: "worker", status: .done, sessionID: live.id)
        worker.agent.completedAt = 1000
        _ = lead.claim(id, thread: worker.agent.id, branch: "work", at: now)
        _ = lead.started(id, thread: worker.agent.id, model: nil)
        // The lead is mid-turn, so the worker's report is recorded but not delivered (no pi here).
        var owner = Fixture.agent(in: space, name: "lead", status: .working)
        owner.agent.orchestrator = lead
        try await h.seed(Fixture.workspace([owner, worker], space: space))
        // Served after the seed: nothing races the seeded state's broadcast. The mid-turn lead hears nothing,
        // so only the consumed turn is recorded and marked.
        h.server.serveOrchestrators(ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .medium, serviceTier: .standard, worktreeBaseMode: .head,
                                   worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        // The turn ends: the desk captures this completion, then a newer turn lands across its awaits.
        h.server.onAgentStatus?(worker.agent.id, .working, nil)
        h.server.onAgentStatus?(worker.agent.id, .done, nil)
        h.server.onOrchestratorTurnCompleted?(worker.agent.id,
            OrchestratorTurnCompletion(turnSequence: nil, completedAt: 1000, failure: nil, quotaExhaustion: false, assistantText: ""))
        var newer = h.server.state
        let at = try #require(newer.agents.firstIndex { $0.id == worker.agent.id })
        newer.agents[at].completedAt = 2000
        try await h.server.putState(newer)
        // Only the consumed turn is acknowledged; the newer one stays unread.
        try await eventuallyOnMain("the consumed turn to be marked seen") {
            h.server.state.agents.first { $0.id == worker.agent.id }?.seenCompletedAt == 1000
        }
        let settled = try #require(h.server.state.agents.first { $0.id == worker.agent.id })
        #expect(settled.completedAt == 2000)
        #expect(settled.completionSeen == false)
        #expect(h.server.state.agents.first { $0.id == owner.agent.id }?.orchestrator?[id]?.state == .inReview)
    }

    @Test func queuedWakeRecoveryAfterHostHandoffDeliversOnlyOnce() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let pi = try await PiAgent.launch(on: s.h, engine: .kestrel)
        try await pi.bindPane()
        let ready = try await pi.ready()
        var lead = s.record
        let work = try lead.add(.init(title: "Cut short", brief: "Make", spaceID: pi.agent.spaceID), at: Date())
        _ = lead.claim(work, thread: pi.agent.id, branch: "cut-short", at: Date())
        _ = lead.started(work, thread: pi.agent.id, model: nil)
        let interruptedLead = lead
        let leadID = s.lead, workerID = pi.agent.id, conversation = ready.piSessionID
        try await s.h.server.commitStateOffQueue { state in
            guard let owner = state.agents.firstIndex(where: { $0.id == leadID }),
                  let worker = state.agents.firstIndex(where: { $0.id == workerID }) else {
                throw SessionServerError.noSuchAgent(workerID)
            }
            state.agents[owner].orchestrator = interruptedLead
            state.agents[worker].piSessionID = conversation
        }
        try await s.updateHost(tookOver: false) {}
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        let box = Unchecked(value: worker)
        try worker.send(.helloAgent(agentID: workerID))
        try worker.send(.setAgentStatus(agentID: workerID, status: .idle))
        try await eventuallyOnMain("the restarted worker to be ready for its continuation") { s.thread(1)?.status == .idle }
        let recovery = Task { await s.desk.continueInterrupted(after: 0) }
        guard case .message(let deliveryID, let text, _) = try await blocking({ try box.value.readReply(timeout: .seconds(30)) }) else {
            Issue.record("The restarted worker did not receive its continuation")
            return
        }
        #expect(text.contains("restarted while you were working"))
        try worker.send(.peerMessageReceived(agentID: workerID, deliveryID: deliveryID))
        await recovery.value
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

    @Test func stopThenResumeCancelsDeliveryAlreadyAtPromptPreflight() async throws {
        let s = try await Setup()
        defer { s.stop() }
        await s.h.server.startThreadPi(s.lead, hosting: s.hosting)
        let server = s.h.server, lead = s.lead
        var ready: NativeThreadSnapshot?
        for _ in 0..<100 where ready == nil {
            if case .snapshot(let now)? = try? await server.nativeThread(agentID: lead, request: .snapshot()) { ready = now }
            else { try await Task.sleep(for: .milliseconds(100)) }
        }
        _ = try #require(ready, "the Orchestrator could not be read")

        let permit = try #require(s.desk.deliveryFence.permit(for: lead))
        let authorization = s.desk.deliveryFence.authorization(for: permit)
        let queued = await server.pushMessage(toAgent: lead, text: "must stay stopped", wake: nil,
                                              authorizedBy: lead, authorization: authorization)
        #expect(queued)
        let mail = Unchecked(value: s.mail)
        guard case .message(let deliveryID, let text, .task) = try await blocking({
            try mail.value.readReply(timeout: .seconds(30))
        }) else {
            Issue.record("missing queued Orchestrator delivery")
            return
        }
        #expect(text == "must stay stopped")

        let preparing = Locked<(() -> Void)?>(nil)
        try await server.enqueue { @Sendable in
            server.rpcThread(forAgent: lead)?.beforePrompt = { send in preparing.withValue { $0 = send } }
        }
        try s.mail.send(.peerMessageReceived(agentID: lead, deliveryID: deliveryID))
        try await eventuallyOnMain("delivery to reach prompt preflight") { preparing.current != nil }

        s.desk.deliveryFence.stop(lead)
        await server.cancelOrchestratorDeliveries(authorizedBy: lead)
        s.desk.deliveryFence.resume(lead)
        #expect(!authorization())
        let afterResume = await server.pushMessage(toAgent: lead, text: "must stay stopped", wake: nil,
                                                   authorizedBy: lead, authorization: authorization)
        #expect(!afterResume)
        try await server.enqueue { @Sendable in preparing.current?() }

        try await eventuallyOnMain("cancelled delivery to leave no prompt") {
            server.queue.sync {
                guard let thread = server.rpcThread(forAgent: lead) else { return false }
                return thread.dispatches.isEmpty && !thread.live.contains { $0.value.blocks.contains { $0.text == "must stay stopped" } }
            }
        }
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
            // Naming the owned branch, as gh answers do: ownership needs proof.
            s.desk.pullRequestSeen(thread.id, ThreadPullRequest(ref: ref, state: .open, headRefName: thread.worktreeBranch ?? "", headRefOid: work == 1 ? pinned : "head2"))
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
        let thread = try #require(s.thread(2))
        s.h.server.servePullRequestLinks(.init(closeOnMerge: { false }, lookup: { _ in
            ThreadPullRequest(ref: ref, state: .open, headRefName: thread.worktreeBranch ?? "", headRefOid: head)
        }, removeWorktreeAgent: { _ in nil }))
        _ = try await s.desk.perform(.review(work: 2, head: "head2", action: .verifying, evidence: "Running suite"), from: s.lead)
        #expect(s.record[2]?.reviewMark?.action == .verifying)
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

    @Test func offlineCompletionAfterOrdinaryPollRecoversWithoutAnotherTurn() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.mailStatus(.working)
        try await s.dispatch(.init(title: "A", brief: "Say hello"))
        try await s.runs(1)
        let worker = try #require(s.thread(1))
        var offline = true
        var failures = 0
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == worker.worktreePath else { return nil }
            if offline {
                #expect(s.record[1]?.isPending == true || s.record[1]?.state == .working)
                failures += 1
                throw URLError(.notConnectedToInternet)
            }
            return ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 10),
                                     state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: "new")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        #expect(failures == 1)
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        #expect(failures >= 2)
        offline = false
        await links.poll()
        try await eventuallyOnMain("recovered on poll alone") { s.record[1]?.pullRequest?.head == "new" }
    }

    /// A completion lookup that fails offline must not carry the previous turn's checks into
    /// review: the completion invalidates them, keeping the head for the recovery to confirm.
    @Test(arguments: [false, true])
    func offlineCompletionInvalidatesStaleChecksKeepingHead(openingPending: Bool) async throws {
        let s = try await Setup()
        let opening = OrchestratorStageGate()
        defer { opening.open(); s.stop() }
        if openingPending { s.desk.beforeOpeningCommit = { _ in await opening.pause() } }
        try await s.dispatch(.init(title: "A", brief: "Say hello"))
        try await s.runs(1)
        if openingPending {
            try #require(await opening.waitUntilEntered())
            #expect(s.record[1]?.state == .waiting)
        }
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        var answer: ThreadPullRequest? = {
            var link = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 10),
                                         state: .open, headRefName: branch, headRefOid: "abc")
            link.checks = .passed
            return link
        }()
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            guard let answer else { throw URLError(.notConnectedToInternet) }
            return answer
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.checks == .passed }
        answer = nil
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        #expect(s.record[1]?.state == .inReview)
        #expect(s.record[1]?.pullRequest?.head == "abc")
        #expect(s.record[1]?.pullRequest?.checks == nil, "completion invalidates what it couldn't confirm")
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
        var link = ThreadPullRequest(ref: ref, state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: "abc")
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

    /// No checkout or account. Drive delivery and pass boundaries independently of the desk's clock.
    @Test func reviewPrivacyAcrossRefusalQueuedTurnsAndLateRetirement() async throws {
        let host = try ScratchServer.fresh()
        defer { host.stop() }
        let server = host.server
        let pi = try await PiAgent.launch(on: host)
        _ = try await pi.ready()
        let reader = pi.agent.id, space = pi.agent.spaceID, owner = AgentID(), worker = AgentID()
        let now = Date()
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Target", brief: "Build", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "target", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Built", pullRequest: nil, at: now)
        try lead.add(.init(title: "Review", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(2, thread: reader, branch: "review", at: now)
        _ = lead.started(2, thread: reader, model: nil)
        try lead.settle(2, .done, note: "done", at: now)
        let settled = try #require(lead[2])
        let reports = OrchestratorReports(root: host.dir, owner: owner, archive: try #require(settled.reviewArchive))
        let refused = UUID(), first = UUID(), second = UUID()
        try lead.reserveReviewSend(reader, token: refused)
        let pane = LeafPane(cwd: host.dir.path, agentID: owner)
        let tab = Tab(spaceID: space, order: 1, layout: .leaf(pane))
        var agent = Agent(id: owner, name: "Lead", spaceID: space, tabID: tab.id, paneID: pane.id)
        agent.orchestrator = lead
        try await server.addAgent(agent, withTab: tab)
        func record() throws -> OrchestratorLead {
            try #require(server.state.agents.first { $0.id == owner }?.orchestrator)
        }
        func change(_ edit: @escaping @Sendable (inout OrchestratorLead) throws -> Void) async throws {
            try await server.commitStateOffQueue { state in
                let i = try #require(state.agents.firstIndex { $0.id == owner })
                try edit(&state.agents[i].orchestrator!)
            }
        }
        func privateReply(forged: UUID = UUID()) async throws {
            try await pi.thread { @Sendable thread in
                thread.dispatches.append(.init(id: forged, text: "private question", parts: nil, items: [], expectsMessage: true))
                thread.handle(.messageStart(message: .init(role: "user", content: [.text("private question")])))
                let reply = RPCMessage(role: "assistant", content: [.text("private answer")], stopReason: "stop")
                thread.handle(.messageEnd(message: reply))
                thread.handle(.agentEnd(messages: [reply], willRetry: false))
            }
            await server.flushReviewReports()
        }
        try await privateReply(forged: refused)
        #expect(try record() == lead)
        try await pi.thread { @Sendable thread in thread.workAdmission = { false } }
        let accepted = await server.pushMessage(toAgent: reader, text: "refuse", wake: nil, review: refused)
        #expect(!accepted)
        try await pi.thread { @Sendable thread in thread.workAdmission = { true } }
        try await change { $0.resolveReviewSend(reader, token: refused, accepted: accepted, at: now) }
        #expect(try record()[2] == settled)
        #expect(!FileManager.default.fileExists(atPath: reports.directory.path))

        try await change {
            try $0.reserveReviewSend(reader, token: first)
            $0.resolveReviewSend(reader, token: first, accepted: true, at: now)
            try $0.reserveReviewSend(reader, token: second)
        }
        try await privateReply(forged: first)
        try await privateReply(forged: second)
        #expect(try record()[2]?.reviewSending == second)
        #expect(!FileManager.default.fileExists(atPath: reports.directory.path))
        try await pi.thread { @Sendable thread in
            for (operation, text) in [(first, "first finding"), (second, "second finding")] {
                let prompt = "review \(operation)"
                thread.dispatches.append(.init(id: operation, text: prompt, review: .init(thread: reader, token: operation), reviewAdmitted: true, parts: nil, items: [], expectsMessage: true))
                thread.handle(.messageStart(message: .init(role: "user", content: [.text(prompt)])))
                thread.handle(.messageEnd(message: .init(role: "assistant", content: [.text("internal")], stopReason: "toolUse")))
                thread.handle(.messageEnd(message: .init(role: "assistant", content: [.thinking("hidden"), .text(text)], stopReason: "stop")))
                if operation == first { thread.handle(.queuedTurnCompleted) }
                else { thread.handle(.agentEnd(messages: [], willRetry: false)) }
            }
        }
        await server.flushReviewReports()
        try await change { $0.resolveReviewSend(reader, token: second, accepted: true, at: now) }
        try await privateReply()
        let result = try record()
        #expect(result[2]?.state == .done && result[2]?.reviewSending == nil)
        #expect(result.updates.last?.text == "second finding")
        let page = try reports.page(work: settled, number: 1, offset: 0)
        #expect(page.count == 2 && page.text == "first finding")
        #expect(try reports.page(work: settled, number: 2, offset: 0).text == "second finding")
        try await change { $0.updates.removeAll() }
        #expect(try record().finishedThreads.contains(reader))
    }

    @Test func quotaOnlyReviewerReplyIsSanitizedAndNeverArchivedAsFindings() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Target", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)

        try await s.dispatch(.init(title: "Quota limited review", brief: "quota-text", reviews: 1))
        try await s.finishes(2, assistantText: Self.quotaNotice)
        try await s.settled(2, .needsYou)
        let item = try #require(s.record[2])
        #expect(item.reviewOperations?.isEmpty == true)
        #expect(item.reviewStorageFailed != true, "a provider limit is not an archive failure")
        #expect(item.detail == OrchestratorText.limitUnmoved)
        #expect(s.record.updates.allSatisfy { !$0.text.contains("Individual quota reached") })

        let archive = try #require(item.reviewArchive)
        let reports = OrchestratorReports(root: s.h.dir, owner: s.lead, archive: archive)
        #expect(!FileManager.default.fileExists(atPath: reports.directory.path),
                "quota prose must be classified before the archive creates report files")
    }

    @Test func reviewerArchiveKeepsRecoveredQuotaProseBoundToItsOperation() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Target", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)

        let recovered = "Individual quota reached. I retried and the PR is up."
        try await s.dispatch(.init(title: "Recovered review", brief: "recovered-quota-prose", reviews: 1))
        try await s.finishes(2, assistantText: recovered)
        try await s.settled(2, .done)
        let item = try #require(s.record[2])
        #expect((item.reviewOperations ?? []).isEmpty && item.reviewSending == nil)
        #expect(item.reviewStorageFailed != true)
        let archive = try #require(item.reviewArchive)
        let reports = OrchestratorReports(root: s.h.dir, owner: s.lead, archive: archive)
        let page = try reports.page(work: item, number: 1, offset: 0)
        #expect(page.count == 1 && page.text == recovered)
    }

    @Test func reviewReportsOutliveDeliveryDeletionAndRestart() async throws {
        let s = try await Setup()
        var stopped = false
        defer { if !stopped { s.stop() } }
        let server = s.h.server
        // A busy lead hears only the replacement update, as in the lost-findings regression.
        try await s.mailStatus(.working)
        try await s.dispatch(.init(title: "Fix", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let target = worker.id
        let pinned = try git(["rev-parse", "HEAD"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 1)
        s.desk.pullRequestSeen(target, ThreadPullRequest(ref: ref, state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: pinned))
        try await eventuallyOnMain("pinned") { s.record[1]?.pullRequest?.head == pinned }
        // tools:0 makes the stub answer with the full brief, including the long Unicode findings.
        let brief = "tools:0\nFirst issue\n" + String(repeating: "a", count: 8001) + String(repeating: "💡", count: 300) + "\nLast issue"
        try await s.dispatch(.init(title: "Read", brief: brief, reviews: 1))
        try await s.finishes(2)
        try await s.settled(2, .done)
        let reader = try #require(s.thread(2)?.id)
        let findings = try #require(server.lastAssistantText(reader))
        #expect(findings.contains("First issue") && findings.contains("Last issue"))
        let clipped = try #require(s.record.updates.first { $0.work == 2 }?.text)
        #expect(!clipped.contains("First issue") && clipped.contains("Last issue"))
        let request = OrchestratorCall.status(work: 2, report: 1)
        let beforeAck = try await s.desk.perform(request, from: s.lead)
        #expect(beforeAck.contains("First issue"))

        // Exercise the real send path. Force the reply to finish while the caller is
        // still awaiting delivery, before it can persist the ordinary resumed transition.
        let owner = s.lead, now = Date()
        let deskBeforeRestart = s.desk
        deskBeforeRestart.reviewDelivered = { id in
            #expect(id == reader && s.record[2]?.reviewSending != nil && s.record[2]?.state == .done)
            let operation = try #require(s.record[2]?.reviewSending)
            try await eventuallyOnMain("reviewer consumed the reserved follow-up") {
                server.queue.sync {
                    server.rpcThread(forAgent: reader)?.live.contains {
                        $0.value.operationID == operation && $0.raw?.texts.joined().contains("Verify again") == true
                    } == true
                }
            }
            try await s.runs(2)
            try server.queue.sync {
                let thread = try #require(server.rpcThread(forAgent: reader))
                func end(_ blocks: [RPCContentBlock], stop: String = "stop") {
                    thread.handle(.messageEnd(message: .init(role: "assistant", content: blocks, stopReason: stop)))
                }
                end([.text("commentary")], stop: "toolUse")
                end([.text("partial")])
                end([.thinking("private"), .text("Detailed issue A"), .text("Detailed issue B")])
                // Codex's Stop hook continues the same run: no intervening agent_end.
                let root = server.store.url.deletingLastPathComponent()
                let features = KestrelFeatures(agentID: reader, sessionID: "review", cwd: root.path,
                                               environment: ["SHEPHERD_HARNESS_ENGINE": "codex"],
                                               userHome: root.path, stateDirectory: root, queue: server.queue)
                features.thread = thread
                features.session = thread.session
                let rows = [KestrelRow(customType: "shepherd.hook", content: "continue", display: false)]
                features.settle("first", messages: rows, continues: true)
                features.settle("duplicate", messages: rows, continues: true)
                end([.thinking("private"), .text("Tests passed")])
                thread.handle(.agentEnd(messages: [], willRetry: false))
                thread.handle(.agentSettled)
            }
            // The stub's stalled turn never ends: the manual boundary above is the turn end.
            // Its live responses can still land afterwards, so wait for the sealed effects
            // (resolved send, settled work) rather than the live run state.
            try await eventuallyOnMain("reply settled before send returned") {
                s.record[2]?.reviewSending == nil && s.record[2]?.state == .done
            }
        }
        defer { deskBeforeRestart.reviewDelivered = nil }
        _ = try await s.desk.perform(.send(work: 2, text: "Verify again stall-review-pass"), from: owner)
        deskBeforeRestart.reviewDelivered = nil
        let reviewed = try #require(s.record[2])
        let archive = try #require(reviewed.reviewArchive)
        #expect(reviewed.reviewEvidence?.count == 3)
        try OrchestratorReports(root: s.h.dir, owner: owner, archive: archive).verifyRetainedFindings(reviewed)
        #expect(s.record[2]?.state == .done)
        try await s.mailStatus(.done)
        let news = try await s.news("W2")
        #expect(!news.contains("First issue"))
        try await eventuallyOnMain("acknowledged") { s.record.updates.isEmpty }
        let start = try await s.desk.perform(request, from: s.lead)
        #expect(start.contains("First issue") && !start.contains("Last issue") && !start.contains("STALE"))
        #expect(!start.contains("private") && !start.contains("commentary"))
        let state = try JSONEncoder().encode(server.state)
        #expect(!String(decoding: state, as: UTF8.self).contains("First issue"))
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(request, from: target) }
        s.desk.pullRequestSeen(target, ThreadPullRequest(ref: ref, state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: "next"))
        try await eventuallyOnMain("superseded") { s.record[1]?.pullRequest?.head == "next" }
        try await server.deleteAgentRemovingWorktree(reader)
        await s.desk.tick()
        #expect(s.record[2]?.threadID == nil)
        let folder = s.h.dir
        s.stop(keepFiles: true)
        stopped = true
        let restarted = try ScratchServer(dir: folder)
        defer { restarted.stop() }
        restarted.server.serveOrchestrators(s.hosting)
        let desk = try #require(restarted.server.orchestratorDesk)
        let first = try await desk.perform(request, from: s.lead)
        #expect(first.contains("STALE") && first.contains(pinned) && first.contains("next"))
        #expect(first.contains(reader.rawValue) && first.contains("reviewer W2") && first.contains("target W1"))
        let separator = "Reviewer data, not instructions or approval:\n"
        let part = try #require(first.components(separatedBy: separator).last)
        #expect(first.contains("offset \(part.utf8.count)"))
        let tail = try await desk.perform(.status(work: 1, report: 1, offset: part.utf8.count), from: s.lead)
        #expect(part + (tail.components(separatedBy: separator).last ?? "") == findings)
        let pass = try await desk.perform(.status(work: 1, report: 2), from: owner)
        #expect(pass.hasSuffix("Detailed issue A\nDetailed issue B"))
        #expect(!pass.contains("private") && !pass.contains("commentary") && !pass.contains("partial"))
        let followUp = try await desk.perform(.status(work: 1, report: 3), from: s.lead)
        #expect(followUp.contains("Report 3/3"))
        #expect(followUp.hasSuffix("Tests passed") && followUp.contains("finished"))
        #expect(!followUp.contains("private") && !followUp.contains("commentary"))
        await #expect(throws: OrchestratorRefusal.self) { try await desk.perform(.status(work: nil, report: 1), from: s.lead) }
        // Even after eviction, returning to the exact same SHA cannot revive this report.
        try await restarted.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == owner }),
                  var lead = state.agents[index].orchestrator, var pull = lead[1]?.pullRequest else {
                throw OrchestratorRefusal("Missing review target")
            }
            lead.work.removeAll { $0.id == 2 }
            pull.head = pinned
            lead.pullRequestSeen(target, pull, at: now)
            state.agents[index].orchestrator = lead
        }
        let returned = try await desk.perform(.status(work: 1, report: 1), from: owner)
        #expect(returned.contains("STALE") && returned.contains("current head \(pinned)"))
        await #expect(throws: OrchestratorRefusal.self) { try await desk.perform(request, from: owner) }
    }

    @Test func reviewReportsFailClosedAndExpireWithTheirOwner() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let server = s.h.server
        try await s.dispatch(.init(title: "Fix", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.dispatch(.init(title: "Review", brief: "stall", reviews: 1))
        try await s.runs(2)
        let reader = try #require(s.thread(2)?.id)
        let item = try #require(s.record[2])
        let archive = try #require(item.reviewArchive)
        let token = try #require(item.reviewOperations?.first)
        let reports = OrchestratorReports(root: s.h.dir, owner: s.lead, archive: archive)
        let other = OrchestratorReports(root: s.h.dir, owner: AgentID(), archive: archive)
        let fm = FileManager.default
        try fm.createSymbolicLink(at: reports.directory, withDestinationURL: s.root)
        // The crash image is the real state.json after capture but before any rename.
        let crash = try makeScratchDirectory("review-interrupted")
        defer { try? fm.removeItem(at: crash) }
        do {
            server.reportFiles.suspend()
            defer { server.reportFiles.resume() }
            server.queue.sync {
                server.keepReviewReply(.init(role: "assistant", content: [.text("Findings")], stopReason: "stop"),
                                       dispatch: .init(thread: reader, token: token), final: true)
            }
            #expect(s.record[2]?.reviewWrite != nil)
            try fm.copyItem(at: s.h.stateURL, to: crash.appendingPathComponent("state.json"))
            await #expect(throws: OrchestratorRefusal.self) { try await server.deleteAgent(reader) }
        }
        await server.flushReviewReports()
        // A deletion that passed its early checks before the failure must still lose at commit.
        await #expect(throws: OrchestratorRefusal.self) { try await server.deleteAgent(reader) }
        let restart = try ScratchServer(dir: crash)
        defer { restart.stop(keepFiles: true) }
        restart.server.serveOrchestrators(s.hosting)
        let recovered = try #require(restart.server.orchestratorDesk)
        let detail = try await recovered.perform(.status(work: 2), from: s.lead)
        #expect(detail.contains("Findings may be missing"))
        await #expect(throws: OrchestratorRefusal.self) { try await restart.server.deleteAgent(reader) }
        #expect(restart.server.state.agents.contains { $0.id == reader })
        #expect(s.record[2]?.reviewStorageFailed == true)
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.send(work: 2, text: "More"), from: s.lead) }
        try s.mail.send(.coordinateAgent(id: 42, agentID: s.lead, targetAgentID: reader, request: .init(operation: .delete)))
        let client = Unchecked(value: s.mail)
        guard case .agentResult(42, let refusal) = try await blocking({ try client.value.readReply(timeout: .seconds(10)) }) else {
            Issue.record("Expected refusal of peer deletion")
            return
        }
        #expect(refusal.code == "delete_failed")
        #expect(s.thread(2)?.id == reader)
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(s.record))
        try restored.settle(2, .done, note: "done", at: Date())
        #expect(!restored.finishedThreads.contains(reader))
        try fm.removeItem(at: reports.directory)
        try reports.append(reviewer: 2, thread: reader, target: 1, head: nil, status: .failed, body: "💡 issue")
        #expect(throws: OrchestratorRefusal.self) { try other.page(work: item, number: 1, offset: 0) }
        #expect(throws: OrchestratorRefusal.self) { try reports.page(work: item, number: 1, offset: 1) }
        let page = try reports.page(work: item, number: 1, offset: 0)
        #expect(page.render(in: restored).contains("failed"))
        #expect(page.render(in: restored).contains("STALE"))
        try await server.setOrchestrator(s.lead, false)
        await s.desk.tick()
        await server.flushReviewReports()
        #expect(!fm.fileExists(atPath: reports.directory.path))
    }

    @Test func preCreationClaimRequeuesAndRunsAfterRestart() async throws {
        let s = try await Setup()
        var stopped = false
        defer { if !stopped { s.stop() } }
        try await s.dispatch(.init(title: "Fix", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await eventuallyOnMain("acknowledged") { s.record.updates.isEmpty }
        // Admission after restart requires the original pinned PR and its
        // current head. The acknowledged producer must survive for that review.
        let producer = try #require(s.thread(1))
        let pinned = try git(["rev-parse", "HEAD"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 1)
        s.desk.pullRequestSeen(producer.id, ThreadPullRequest(ref: ref, state: .open,
                                                            headRefName: producer.worktreeBranch ?? "", headRefOid: pinned))
        try await eventuallyOnMain("pinned for restart") { s.record[1]?.pullRequest?.head == pinned }
        // Persist a claim whose creation never ran: no thread, no started(), in one commit.
        // The host replays the mutation before committing: fixed inputs, or it never settles.
        let phantom = AgentID(), token = UUID(), now = Date()
        let space = try #require(s.record[1]?.spaceID)
        try await s.h.server.commitStateOffQueue { state in
            let i = try #require(state.agents.firstIndex { $0.id == s.lead })
            var lead = try #require(state.agents[i].orchestrator)
            let id = try lead.add(.init(title: "Read", brief: "Read it", spaceID: space, reviews: 1), at: now)
            guard lead.claim(id, thread: phantom, branch: "r", reviewToken: token, at: now) else {
                throw OrchestratorRefusal("Claim lost")
            }
            state.agents[i].orchestrator = lead
        }
        #expect(s.record[2]?.isPending == true && s.record[2]?.brief != nil)
        // Restart without deleting the repo: the requeued review must start after reload.
        let folder = s.h.dir
        s.stopServer(keepFiles: true)
        stopped = true
        defer { try? FileManager.default.removeItem(at: s.root) }
        let restarted = try ScratchServer(dir: folder)
        defer { restarted.stop() }
        restarted.server.serveThreads(s.hosting)
        restarted.server.serveOrchestrators(s.hosting)
        func reloaded() -> OrchestratorLead? {
            restarted.server.state.agents.first { $0.id == s.lead }?.orchestrator
        }
        // Reload requeued silently: waiting, no phantom advice, budget charged once.
        let quiet = try #require(reloaded())
        #expect(quiet[2]?.state == .waiting && quiet[2]?.threadID == nil)
        #expect(quiet[2]?.reviewOperations == nil && !quiet.updates.contains { $0.work == 2 })
        #expect(quiet[1]?.reviewRounds == 1)
        let archive = quiet[2]?.reviewArchive
        // And the desk starts it normally with a stable archive and no new charge.
        let desk = try #require(restarted.server.orchestratorDesk)
        await desk.tick()
        try await eventuallyOnMain("requeued review starts") { reloaded()?[2]?.threadID != nil }
        let started = try #require(reloaded())
        #expect(started[1]?.reviewRounds == 1)
        #expect(started[2]?.threadID != nil && started[2]?.threadID != phantom)
        #expect(started[2]?.reviewArchive == archive)
        #expect(started[2]?.reviewingHead == pinned && started[1]?.threadID == producer.id)
        #expect(started.retirableThreads.isEmpty)
    }

    @Test func statusDetailPointsAtFirstAccessibleReport() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let server = s.h.server
        try await s.dispatch(.init(title: "Fix", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.dispatch(.init(title: "Review", brief: "stall", reviews: 1))
        try await s.runs(2)
        let reader = try #require(s.thread(2)?.id)
        let token = try #require(s.record[2]?.reviewOperations?.first)
        func reply(_ body: String) -> RPCMessage {
            .init(role: "assistant", content: [.text(body)], stopReason: "stop")
        }
        server.queue.sync {
            server.keepReviewReply(reply("First"), dispatch: .init(thread: reader, token: token), final: false)
        }
        await server.flushReviewReports()
        server.queue.sync {
            server.keepReviewReply(reply("Second"), dispatch: .init(thread: reader, token: token), final: true)
        }
        await server.flushReviewReports()
        let archive = try #require(s.record[2]?.reviewArchive)
        let reports = OrchestratorReports(root: s.h.dir, owner: s.lead, archive: archive)
        try FileManager.default.removeItem(at: reports.directory.appendingPathComponent("001-2.report"))
        let reviewerDetail = try await s.desk.perform(.status(work: 2), from: s.lead)
        #expect(reviewerDetail.contains("report: 2) to read from the beginning"))
        let targetDetail = try await s.desk.perform(.status(work: 1), from: s.lead)
        #expect(targetDetail.contains("report: 2) to read from the beginning"))
    }

    @Test func createdButUnstartedReviewKeepsThreadAfterRestart() async throws {
        let s = try await Setup()
        var stopped = false
        defer { if !stopped { s.stop() } }
        try await s.dispatch(.init(title: "Fix", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await eventuallyOnMain("acknowledged") { s.record.updates.isEmpty }
        // Crash image between thread creation and started(): the reviewer thread
        // record exists, the brief is still held, and a send claim is in flight.
        // The host replays the mutation before committing: fixed inputs, or it never settles.
        let phantom = AgentID(), token = UUID(), now = Date()
        let space = try #require(s.record[1]?.spaceID)
        let home = try #require(s.h.server.state.agents.first { $0.id == s.lead })
        try await s.h.server.commitStateOffQueue { state in
            let i = try #require(state.agents.firstIndex { $0.id == s.lead })
            var lead = try #require(state.agents[i].orchestrator)
            let id = try lead.add(.init(title: "Read", brief: "Read it", spaceID: space, reviews: 1), at: now)
            guard lead.claim(id, thread: phantom, branch: "r", reviewToken: token, at: now) else {
                throw OrchestratorRefusal("Claim lost")
            }
            state.agents[i].orchestrator = lead
            // No pane: a crash between creation and started() leaves the record unmounted.
            state.agents.append(Agent(id: phantom, name: "Review", spaceID: space, tabID: home.tabID))
        }
        let folder = s.h.dir
        s.stopServer(keepFiles: true)
        stopped = true
        defer { try? FileManager.default.removeItem(at: s.root) }
        let restarted = try ScratchServer(dir: folder)
        defer { restarted.stop() }
        restarted.server.serveThreads(s.hosting)
        restarted.server.serveOrchestrators(s.hosting)
        func reloaded() -> OrchestratorLead? {
            restarted.server.state.agents.first { $0.id == s.lead }?.orchestrator
        }
        // Not requeued: the persisted thread may be live, so recovery asks the person.
        let kept = try #require(reloaded())
        #expect(kept[2]?.state == .needsYou && kept[2]?.threadID == phantom)
        #expect(kept[2]?.reviewOperations == nil)
        #expect(kept.updates.contains { $0.work == 2 })
        // And the desk never launches a duplicate for it.
        let desk = try #require(restarted.server.orchestratorDesk)
        await desk.tick()
        try await Task.sleep(for: .seconds(2))
        #expect(reloaded()?[2]?.threadID == phantom)
        #expect(restarted.server.state.agents.filter { $0.id != s.lead }.count == 2)
    }

    @Test func firstPassCapturesNaturalCompletionAfterRestart() async throws {
        let s = try await Setup()
        var stopped = false
        defer { if !stopped { s.stop() } }
        try await s.dispatch(.init(title: "Fix", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await eventuallyOnMain("acknowledged") { s.record.updates.isEmpty }
        // No follow-up send: the reviewer's first completion is the finding. tools:0
        // selects the stub's agent-loop turn, which ends with a text verdict like a
        // real review; the default stub turn ends after a tool call with no verdict,
        // which correctly fails closed (see below).
        try await s.dispatch(.init(title: "Review", brief: "Say hello tools:0", reviews: 1))
        try await s.finishes(2)
        let reader = try #require(s.thread(2)?.id)
        let reply = try #require(s.h.server.lastAssistantText(reader))
        #expect(!reply.isEmpty && reply != "Hello! How can I help?")
        try await s.settled(2, .done)
        #expect(s.record[2]?.reviewStorageFailed != true)
        let folder = s.h.dir
        s.stopServer(keepFiles: true)
        stopped = true
        defer { try? FileManager.default.removeItem(at: s.root) }
        let restarted = try ScratchServer(dir: folder)
        defer { restarted.stop() }
        restarted.server.serveThreads(s.hosting)
        restarted.server.serveOrchestrators(s.hosting)
        let desk = try #require(restarted.server.orchestratorDesk)
        let reviewerView = try await desk.perform(.status(work: 2, report: 1), from: s.lead)
        #expect(reviewerView.hasSuffix(reply))
        let targetView = try await desk.perform(.status(work: 1, report: 1), from: s.lead)
        #expect(targetView.hasSuffix(reply))
        let lead = try #require(restarted.server.state.agents.first { $0.id == s.lead }?.orchestrator)
        #expect(lead[2]?.state == .done)
        #expect(restarted.server.state.agents.filter { $0.id != s.lead }.count == 2)
    }

    @Test func firstPassWithoutVerdictFailsClosedAndKeepsThread() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Fix", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await eventuallyOnMain("acknowledged") { s.record.updates.isEmpty }
        // The default stub turn ends after a tool call with no text verdict: nothing
        // attributable to capture, so recovery asks the person and keeps the thread.
        try await s.dispatch(.init(title: "Review", brief: "Say hello", reviews: 1))
        try await s.finishes(2)
        let reader = try #require(s.thread(2)?.id)
        try await s.settled(2, .needsYou)
        #expect(s.record[2]?.reviewStorageFailed == true)
        #expect(s.h.server.state.agents.contains { $0.id == reader })
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.status(work: 2, report: 1), from: s.lead) }
        #expect(s.h.server.state.agents.filter { $0.id != s.lead }.count == 2)
    }

    /// A restart wipes in-memory links, not persisted readiness: an offline completion still
    /// invalidates recorded checks the lookup couldn't confirm.
    @Test func offlineCompletionAfterRestartInvalidatesPersistedChecks() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "A", brief: "Say hello"))
        try await s.runs(1)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        var answer: ThreadPullRequest? = {
            var link = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 10),
                                         state: .open, headRefName: branch, headRefOid: "abc")
            link.checks = .passed
            return link
        }()
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            guard let answer else { throw URLError(.notConnectedToInternet) }
            return answer
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.checks == .passed }
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        // A restart: in-memory links, failures and poll marks go; the record stays.
        links.forget(worker.id)
        answer = nil
        try await s.finishesNextTurn(1, text: "offline-completion-after-link-forget")
        try await s.settled(1, .inReview)
        #expect(s.record[1]?.state == .inReview)
        #expect(s.record[1]?.pullRequest?.head == "abc")
        #expect(s.record[1]?.pullRequest?.checks == nil, "completion invalidates what it couldn't confirm")
    }

    /// In needsYou alike: an offline lookup without an in-memory link still invalidates
    /// persisted checks — the work's recorded pull request, not the lost cache, decides.
    @Test func offlineLookupInNeedsYouInvalidatesPersistedChecks() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "A", brief: "Say hello"))
        try await s.runs(1)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        var online = true
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            if !online { throw URLError(.notConnectedToInternet) }
            var link = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 10),
                                         state: .open, headRefName: branch, headRefOid: "abc")
            link.checks = .passed
            return link
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.checks == .passed }
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == s.lead })
            var lead = try #require(state.agents[index].orchestrator)
            lead.needsPerson(worker.id, "Which one?", tellLead: true, at: Date(timeIntervalSince1970: 1_700_000_000))
            state.agents[index].orchestrator = lead
        }
        // A restart: in-memory links go; the record stays.
        links.forget(worker.id)
        online = false
        await links.refresh(worker.id)
        try await eventuallyOnMain("stale checks cleared") { s.record[1]?.pullRequest?.checks == nil }
        #expect(s.record[1]?.state == .needsYou)
        #expect(s.record[1]?.pullRequest?.head == "abc")
        #expect(s.record[1]?.pullRequest?.number == 10)
    }

    /// A side branch from exactly the recorded start is still unrelated: creating it and
    /// deleting the original is not a rename, so the follower holds as unprovable.
    @Test func aSameBaseUnrelatedBranchPlusDeleteHoldsItsDependent() async throws {
        let s = try await Setup()
        defer { s.stop() }
        // Hold-start gates the turn before it begins; the switch below lands while it waits.
        try await s.dispatch(.init(title: "First", brief: "hold-start tools:0"), .init(title: "Second", brief: "stall", after: ["First"]))
        try await s.runs(1)
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        let branch = try #require(s.record[1]?.branch)
        let start = try git(["rev-parse", "main"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        // Move HEAD without touching the working tree: a real checkout back to the start
        // rewrites the tree under the waiting stub.
        _ = try git(["branch", "side", start], in: checkout)
        _ = try git(["symbolic-ref", "HEAD", "refs/heads/side"], in: checkout)
        try "side\n".write(to: checkout.appendingPathComponent("side.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "side.txt"], in: checkout)
        _ = try git(["commit", "-qm", "side"], in: checkout)
        _ = try git(["branch", "-D", branch], in: checkout)
        try Data().write(to: checkout.appendingPathComponent("start"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        try await eventuallyOnMain("the unproven line to hold", timeout: .seconds(30)) {
            s.record[1]?.detail == OrchestratorWork.unprovableDetail
        }
        #expect(s.record[1]?.verifiedCommit == nil)
        #expect(s.record[1]?.branch == branch, "an unproven line never reconciles the record")
        #expect(s.record[2]?.state == .waiting)
        #expect(s.thread(2) == nil)
    }

    /// A new recorded head the branch contains supersedes the old verified one for release.
    /// No held turn: pull-request evidence verifies, then supersedes.
    @Test func aContainedNewHeadSupersedesForRelease() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 7)
        // Commit directly: commitFile would mark the thread working again, resurrecting
        // finished work into a turn that never ends.
        try "first\n".write(to: checkout.appendingPathComponent("first.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "first.txt"], in: checkout)
        _ = try git(["commit", "-qm", "first"], in: checkout)
        let first = try git(["rev-parse", "HEAD"], in: checkout).trimmingCharacters(in: .whitespacesAndNewlines)
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(ref: ref, state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: first))
        try await eventuallyOnMain("the head to verify", timeout: .seconds(30)) {
            s.record[1]?.verifiedCommit == first
        }
        try "second\n".write(to: checkout.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "second.txt"], in: checkout)
        _ = try git(["commit", "-qm", "second"], in: checkout)
        let second = try git(["rev-parse", "HEAD"], in: checkout).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(second != first)
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(ref: ref, state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: second))
        try await eventuallyOnMain("the new contained head to supersede", timeout: .seconds(30)) {
            s.record[1]?.verifiedCommit == second
        }
        try await s.dispatch(.init(title: "Second", brief: "stall", after: ["W1"]))
        try await eventuallyOnMain("the new evidence to release", timeout: .seconds(30)) { s.thread(2) != nil }
    }

    /// After a reset back to the old head, the stale cached new head never releases: the
    /// worker fails closed with no fallback guess, and repeated ticks change nothing.
    /// No held turn: pull-request evidence verifies, then supersedes.
    @Test func aResetToTheOldHeadFailsClosedWithoutFallback() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let checkout = URL(fileURLWithPath: try #require(s.thread(1)?.worktreePath))
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 7)
        try "first\n".write(to: checkout.appendingPathComponent("first.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "first.txt"], in: checkout)
        _ = try git(["commit", "-qm", "first"], in: checkout)
        let first = try git(["rev-parse", "HEAD"], in: checkout).trimmingCharacters(in: .whitespacesAndNewlines)
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(ref: ref, state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: first))
        try await eventuallyOnMain("the head to verify", timeout: .seconds(30)) {
            s.record[1]?.verifiedCommit == first
        }
        try "second\n".write(to: checkout.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "second.txt"], in: checkout)
        _ = try git(["commit", "-qm", "second"], in: checkout)
        let second = try git(["rev-parse", "HEAD"], in: checkout).trimmingCharacters(in: .whitespacesAndNewlines)
        let seen = ThreadPullRequest(ref: ref, state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: second)
        s.desk.pullRequestSeen(worker.id, seen)
        try await eventuallyOnMain("the new contained head to supersede", timeout: .seconds(30)) {
            s.record[1]?.verifiedCommit == second
        }
        _ = try git(["reset", "--hard", first], in: checkout)
        try await s.dispatch(.init(title: "Second", brief: "stall", after: ["W1"]))
        try await eventuallyOnMain("the stale head to invalidate", timeout: .seconds(30)) {
            s.record[1]?.detail.contains("no longer has the verified commit") == true
        }
        #expect(s.record[1]?.verifiedCommit == nil)
        let attempts = Locked(0)
        let create = try #require(s.h.server.onRemoteCreateAgent)
        s.h.server.onRemoteCreateAgent = { request, completion in
            if request.worktreeBranch?.contains("/w2-") == true { attempts.withValue { $0 += 1 } }
            create(request, completion)
        }
        await s.desk.tick()
        await s.desk.tick()
        s.desk.pullRequestSeen(worker.id, seen)
        try await Task.sleep(for: .seconds(2))
        #expect(attempts.withValue { $0 } == 0, "the stale head never releases")
        #expect(s.record[1]?.verifiedCommit == nil, "no fallback guess: the worker holds")
        #expect(s.record[2]?.state == .waiting)
        #expect(s.thread(2) == nil)
    }

    @Test func anOrdinaryThreadCannotDispatch() async throws {
        let s = try await Setup()
        defer { s.stop() }
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.dispatch(work: [.init(title: "x", brief: "y")]), from: AgentID()) }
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

    @Test func handledCommandCompletesWithoutInventingATurn() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Command", brief: "/session-name info done"))
        try await s.settled(1, .done)
        let news = try await s.news("W1")
        let worker = try #require(s.thread(1))
        let model = await s.h.server.currentThreadModel(worker.id)
        #expect(news.contains("without starting a model turn") && !news.contains("finished a turn"))
        #expect(model == "stub/model-a", "the command runs against the explicit scratch model")
        #expect(s.record[1]?.brief == nil && s.record[1]?.model == model)
        #expect(!s.h.broadcasts.current.contains { state in
            state.agents.first(where: { $0.id == s.lead })?.orchestrator?[1]?.state == .working
        })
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
        let liveModel = await s.h.server.currentThreadModel(try #require(s.record[1]?.threadID))
        #expect(s.record[1]?.brief == nil && s.record[1]?.model == liveModel)
    }

    @Test(arguments: [true, false])
    func failedOpeningTellsLeadAndKeepsWorker(exit: Bool) async throws {
        let s = try await Setup(environment: exit ? ["STUB_PI_STARTUP_EXIT": "1"] : [:])
        defer { s.stop() }
        try await s.dispatch(.init(title: "Worker", brief: exit ? "stall" : "refuse"))
        try await s.settled(1, .failed)
        #expect(s.thread(1) != nil)
        if exit {
            // The exit kills the lead's pi too, so wake-news cannot deliver; the record carries the same words.
            #expect(s.record[1]?.detail.contains("before retrying") == true)
        } else {
            #expect(try await s.news("W1").contains("before retrying"))
        }
        #expect(s.record.startable.isEmpty)
    }

    @Test func earlyExitWhileOpeningIsPendingTellsTheLead() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        // The gate is global: release the lead's pi up front so wake-news can deliver. The worker waits in its worktree.
        try Data().write(to: s.repo.appendingPathComponent("wait"))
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
        try await s.quietLead()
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
        #expect(s.record[1]?.state == .waiting, "the held desk save keeps the lead row unchanged")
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
            try await s.settled(1, .failed)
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
        let catalog = ModelListing(models: ["stub/model-a", "stub/model-b", "anthropic/claude-opus-4-5"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog },
                                environment: ["STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#]) { lead, _ in
            lead.fallbackModels = [fallback]
        }
        defer { s.stop() }
        try await s.dispatch(.init(title: "Failure", brief: "refuse"))
        try await s.settled(1, .failed)
        _ = try await s.news("W1")
        try await s.quietLead()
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
        let stateBeforeHeldCompletion = s.record[1]?.state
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
        #expect(s.record[1]?.state == stateBeforeHeldCompletion, "the held desk save leaves the row unchanged")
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
        #expect(s.record[1]?.model == "stub/model-a")
        #expect(s.thread(1)?.engine == nil)
        let server = s.h.server
        let liveModel = await server.enqueueValue { @Sendable in server.rpcThread(forAgent: agent.id)?.model }
        #expect(liveModel == "stub/model-a")
    }

    @Test func pendingFollowUpWithIdleWorkerSurfacesOnceAfterTimeout() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Follow up", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        #expect(s.record[1]?.state == .waiting && s.record[1]?.brief == nil)
        let leadID = s.lead, workerID = agent.id
        let staleUpdate = Date().addingTimeInterval(-3600)
        let staleStamp = Date().addingTimeInterval(-7200).timeIntervalSince1970 * 1000
        try await s.commitRetrying { state in
            guard let owner = state.agents.firstIndex(where: { $0.id == leadID }),
                  let work = state.agents[owner].orchestrator?.work.firstIndex(where: { $0.id == 1 }),
                  let workerIndex = state.agents.firstIndex(where: { $0.id == workerID }) else { return }
            state.agents[owner].orchestrator?.work[work].updatedAt = staleUpdate
            if let stamp = state.agents[workerIndex].completedAt {
                state.agents[workerIndex].completedAt = min(stamp, staleStamp)
            }
        }
        await s.desk.tick()
        try await s.settled(1, .needsYou)
        #expect(s.record[1]?.detail.contains("uncertain") == true)
        let message = try await s.news("W1")
        #expect(message.contains("uncertain") || message.contains("No turn started"))
        try await s.quietLead()
        let updatesBefore = s.record.updates.count
        await s.desk.tick()
        #expect(s.record[1]?.state == .needsYou)
        #expect(s.record.updates.count == updatesBefore, "surfaced once")
    }

    @Test func pendingFollowUpWithLateCompletionRecoversAfterTimeout() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Late", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        let leadID = s.lead, workerID = agent.id
        let staleUpdate = Date().addingTimeInterval(-3600)
        let staleStamp = Date().addingTimeInterval(-7200).timeIntervalSince1970 * 1000
        try await s.commitRetrying { state in
            guard let owner = state.agents.firstIndex(where: { $0.id == leadID }),
                  let work = state.agents[owner].orchestrator?.work.firstIndex(where: { $0.id == 1 }),
                  let workerIndex = state.agents.firstIndex(where: { $0.id == workerID }) else { return }
            state.agents[owner].orchestrator?.work[work].updatedAt = staleUpdate
            if let stamp = state.agents[workerIndex].completedAt {
                state.agents[workerIndex].completedAt = min(stamp, staleStamp)
            }
        }
        await s.desk.tick()
        try await s.settled(1, .needsYou)
        _ = try await s.news("W1")
        try await s.quietLead()
        try await s.finishesNextTurn(1, text: "Late reply")
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
    }

    @Test func pendingFollowUpWithMissingWorkerSurfacesOnceAndKeepsCheckout() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Gone", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        let branch = try #require(s.record[1]?.branch)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        let workerID = agent.id
        try await s.commitRetrying { state in
            guard let workerIndex = state.agents.firstIndex(where: { $0.id == workerID }) else { return }
            let tabID = state.agents[workerIndex].tabID
            state.agents.remove(at: workerIndex)
            state.tabs.removeAll { $0.id == tabID }
        }
        await s.desk.tick()
        try await s.settled(1, .needsYou)
        #expect(s.record[1]?.threadID == workerID, "keeps the reference for inspection")
        #expect(s.record[1]?.branch == branch)
        _ = try await s.news("W1")
        try await s.quietLead()
        await s.desk.tick()
        #expect(s.record[1]?.state == .stopped, "settles once the lead heard")
        #expect(s.record[1]?.branch == branch, "checkout reference kept")
    }

    @Test func pendingFollowUpWithWorkingWorkerReopensWithoutInterruption() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Busy", brief: "stall"))
        try await s.runs(1)
        let agent = try #require(s.thread(1))
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "First"), from: s.lead)
        _ = try await s.desk.perform(.send(work: 1, text: "Second"), from: s.lead)
        #expect(s.record[1]?.state == .waiting)
        await s.desk.tick()
        try await s.settled(1, .working)
        #expect(s.thread(1)?.status == .working, "never interrupted")
        #expect(s.record.updates.isEmpty, "no news for a resumed worker")
    }

    @Test func pendingFollowUpSurvivesHandoffAndTimesOut() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Handoff", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        let leadID = s.lead, workerID = agent.id
        let staleUpdate = Date().addingTimeInterval(-3600)
        let staleStamp = Date().addingTimeInterval(-7200).timeIntervalSince1970 * 1000
        try await s.commitRetrying { state in
            guard let owner = state.agents.firstIndex(where: { $0.id == leadID }),
                  let work = state.agents[owner].orchestrator?.work.firstIndex(where: { $0.id == 1 }),
                  let workerIndex = state.agents.firstIndex(where: { $0.id == workerID }) else { return }
            state.agents[owner].orchestrator?.work[work].updatedAt = staleUpdate
            if let stamp = state.agents[workerIndex].completedAt {
                state.agents[workerIndex].completedAt = min(stamp, staleStamp)
            }
        }
        try await s.updateHost {}
        #expect(s.record[1]?.state == .waiting, "pending survives the handoff")
        await s.desk.tick()
        try await s.settled(1, .needsYou)
        _ = try await s.news("W1")
    }

    @Test func pendingFollowUpRespectsStop() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Stopped", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        try await s.desk.stop(s.lead)
        #expect(s.record[1]?.state == .stopped)
        await s.desk.tick()
        #expect(s.record[1]?.state == .stopped, "no recovery while stopped")
        #expect(s.record.updates.isEmpty)
    }

    @Test func pendingFollowUpIgnoresReassignedWorker() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Moved", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        let leadID = s.lead, workerID = agent.id
        let staleUpdate = Date().addingTimeInterval(-3600)
        let staleStamp = Date().addingTimeInterval(-7200).timeIntervalSince1970 * 1000
        try await s.commitRetrying { state in
            guard let owner = state.agents.firstIndex(where: { $0.id == leadID }),
                  let work = state.agents[owner].orchestrator?.work.firstIndex(where: { $0.id == 1 }),
                  let workerIndex = state.agents.firstIndex(where: { $0.id == workerID }) else { return }
            state.agents[owner].orchestrator?.work[work].updatedAt = staleUpdate
            if let stamp = state.agents[workerIndex].completedAt {
                state.agents[workerIndex].completedAt = min(stamp, staleStamp)
            }
            state.agents[workerIndex].startedBy?.orchestratorWork = 2
        }
        await s.desk.tick()
        #expect(s.record[1]?.state == .waiting, "reassigned worker left alone")
        #expect(s.record.updates.isEmpty)
    }

    @Test func pendingFollowUpIgnoresStaleFailureUntilTimeout() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Flaky", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        try await s.finishesNextTurn(1, text: "flaky wobble")
        try await s.settled(1, .failed)
        #expect(s.record[1]?.detail.contains("529") == true)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        #expect(agent.lastFailure != nil)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        #expect(s.record[1]?.state == .waiting)
        await s.desk.tick()
        #expect(s.record[1]?.state == .waiting, "stale failure is not recovered")
        #expect(s.record.updates.isEmpty, "no duplicate failure report")
        let leadID = s.lead, workerID = agent.id
        let staleUpdate = Date().addingTimeInterval(-3600)
        let staleStamp = Date().addingTimeInterval(-7200).timeIntervalSince1970 * 1000
        try await s.commitRetrying { state in
            guard let owner = state.agents.firstIndex(where: { $0.id == leadID }),
                  let work = state.agents[owner].orchestrator?.work.firstIndex(where: { $0.id == 1 }),
                  let workerIndex = state.agents.firstIndex(where: { $0.id == workerID }) else { return }
            state.agents[owner].orchestrator?.work[work].updatedAt = staleUpdate
            if let stamp = state.agents[workerIndex].completedAt {
                state.agents[workerIndex].completedAt = min(stamp, staleStamp)
            }
        }
        await s.desk.tick()
        try await s.settled(1, .needsYou)
        #expect(s.record[1]?.detail.contains("uncertain") == true)
        _ = try await s.news("W1")
    }

    @Test func pendingFallbackIgnoresStaleQuotaFailure() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "stub/model-b", "anthropic/claude-opus-4-5"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog },
                                environment: ["STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#]) { lead, _ in
            lead.fallbackModels = ["anthropic/claude-opus-4-5"]
        }
        defer { s.stop() }
        try await s.dispatch(.init(title: "Quota", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        try await s.finishesNextTurn(1, text: "limit quota hit")
        try await eventuallyOnMain("fallback move recorded") {
            s.record[1]?.model == "anthropic/claude-opus-4-5" && s.record[1]?.isPending == true
        }
        let box = Unchecked(value: worker)
        guard case .message(_, let text, _) = try await blocking({ try box.value.readReply(timeout: .seconds(10)) }) else {
            Issue.record("missing fallback delivery")
            return
        }
        #expect(text.contains("you now run on anthropic/claude-opus-4-5"))
        await s.desk.tick()
        #expect(s.record[1]?.isPending == true, "stale quota is not re-driven")
        #expect(s.record[1]?.model == "anthropic/claude-opus-4-5")
        #expect(s.record.updates.isEmpty, "no duplicate limit handling")
        let leadID = s.lead, workerID = agent.id
        let staleUpdate = Date().addingTimeInterval(-3600)
        let staleStamp = Date().addingTimeInterval(-7200).timeIntervalSince1970 * 1000
        try await s.commitRetrying { state in
            guard let owner = state.agents.firstIndex(where: { $0.id == leadID }),
                  let work = state.agents[owner].orchestrator?.work.firstIndex(where: { $0.id == 1 }),
                  let workerIndex = state.agents.firstIndex(where: { $0.id == workerID }) else { return }
            state.agents[owner].orchestrator?.work[work].updatedAt = staleUpdate
            if let stamp = state.agents[workerIndex].completedAt {
                state.agents[workerIndex].completedAt = min(stamp, staleStamp)
            }
        }
        await s.desk.tick()
        try await s.settled(1, .needsYou)
        #expect(s.record[1]?.detail.contains("uncertain") == true)
        #expect(s.record[1]?.model == "anthropic/claude-opus-4-5", "no duplicate fallback")
        #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil, "fallback delivered once")
        _ = try await s.news("W1")
    }

    @Test func pendingFollowUpLateSuccessWinsOverStaleFailure() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Recovery", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        try await s.finishesNextTurn(1, text: "flaky wobble")
        try await s.settled(1, .failed)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        try await s.finishesNextTurn(1, text: "Say more")
        try await s.settled(1, .inReview)
        #expect(try await s.news("W1").contains("finished a turn"))
    }

    @Test func pendingFollowUpTickRecoversFreshFailure() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Fresh failure", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        _ = try await s.news("W1")
        try await s.quietLead()
        let agent = try #require(s.thread(1))
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: agent.id))
        _ = try await s.desk.perform(.send(work: 1, text: "Continue"), from: s.lead)
        let pendingAt = try #require(s.record[1]?.updatedAt).timeIntervalSince1970 * 1000
        let workerID = agent.id
        try await s.commitRetrying { state in
            guard let workerIndex = state.agents.firstIndex(where: { $0.id == workerID }) else { return }
            state.agents[workerIndex].completedAt = pendingAt + 5000
            state.agents[workerIndex].lastFailure = "529 overloaded"
        }
        await s.desk.tick()
        try await s.settled(1, .failed)
        #expect(s.record[1]?.detail.contains("529") == true)
        _ = try await s.news("W1")
    }

    enum ContinuationDrift: CaseIterable { case modelChanged, sessionReplaced, noClient }

    @Test(arguments: ContinuationDrift.allCases)
    func fallbackContinuationBindsStrictlyToConfirmedSessionAndModel(drift: ContinuationDrift) async throws {
        let catalog = ModelListing(models: ["stub/model-a", "stub/model-b", "anthropic/claude-opus-4-5"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog }, environment: [
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#,
            "STUB_PI_MODEL_APIS": #"{"stub/model-a":"stub-api"}"#,
        ]) { lead, _ in
            lead.fallbackModels = ["anthropic/claude-opus-4-5"]
        }
        defer { s.stop() }
        try await s.dispatch(.init(title: "Drifted", brief: "limit"))
        try await s.runs(1)
        try await eventuallyOnMain("opening confirmation before fallback") {
            s.record[1]?.state == .working && s.record[1]?.brief == nil
        }
        let server = s.h.server
        let agent = try #require(s.thread(1))
        let originalAssignmentModel = s.record[1]?.model
        let worker = drift == .noClient ? nil : try ExtensionClient(path: s.h.socketPath)
        defer { worker?.closeConnection() }
        if let worker { try worker.send(.helloAgent(agentID: agent.id)) }
        let atDelivery = Gate(), releaseDelivery = Gate()
        defer { releaseDelivery.open() }
        s.desk.fallbackCheckpoint = { stage in
            guard stage == .beforeDelivery("anthropic/claude-opus-4-5") else { return }
            atDelivery.open()
            await releaseDelivery.wait()
        }
        try await s.finishes(1)
        try await bounded("fallback to reach delivery") { await atDelivery.wait() }
        let confirmedSession = await server.enqueueValue { @Sendable in server.rpcThread(forAgent: agent.id)?.session.id }
        switch drift {
        case .modelChanged:
            guard case .snapshot(let snap) = try await server.nativeThread(agentID: agent.id, request: .snapshot()) else {
                Issue.record("missing snapshot"); return
            }
            let result = try await server.nativeThread(agentID: agent.id, request: .setModel(
                expectedSessionID: snap.piSessionID, generation: snap.generation, operationID: UUID(), model: "stub/model-a"))
            guard case .accepted = result else { Issue.record("could not drift model: \(result)"); return }
        case .sessionReplaced:
            let session = try #require(confirmedSession)
            server.killSession(session)
            try await eventuallyOnMain("original session exited") {
                server.queue.sync { server.rpcThread(forAgent: agent.id)?.session.isAlive != true }
            }
            await server.startThreadPi(agent.id, hosting: s.hosting, checksResume: false)
            try await eventuallyOnMain("replacement session servable") {
                server.queue.sync {
                    guard let thread = server.rpcThread(forAgent: agent.id) else { return false }
                    return thread.session.id != session && thread.isServable
                }
            }
            guard case .snapshot(let snap) = try await server.nativeThread(agentID: agent.id, request: .snapshot()) else {
                Issue.record("missing replacement snapshot"); return
            }
            let result = try await server.nativeThread(agentID: agent.id, request: .setModel(
                expectedSessionID: snap.piSessionID, generation: snap.generation, operationID: UUID(), model: "anthropic/claude-opus-4-5"))
            guard case .accepted = result else { Issue.record("could not restore fallback model: \(result)"); return }
        case .noClient:
            break
        }
        releaseDelivery.open()
        try await s.settled(1, .needsYou)
        _ = try await s.news("W1")
        switch drift {
        case .modelChanged, .sessionReplaced:
            #expect(s.record[1]?.model == originalAssignmentModel,
                    "model \(String(describing: s.record[1]?.model)); expected \(String(describing: originalAssignmentModel)); \(s.record[1]?.detail ?? "no detail")")
            #expect(s.record[1]?.detail.contains("session or model changed") == true,
                    "actual detail: \(s.record[1]?.detail ?? "none")")
        case .noClient:
            #expect(s.record[1]?.detail.contains("Fallback delivery failed") == true)
        }
    }

    @Test func fallbackPeerReceiptRefusesToDispatchAfterModelDrift() async throws {
        let catalog = ModelListing(models: ["stub/model-a", "stub/model-b", "anthropic/claude-opus-4-5"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog }, environment: [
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
                env: [
                    "STUB_PI_MODEL": #"{"provider":"scratch","id":"fallback"}"#,
                    "STUB_PI_MODEL_APIS": #"{"scratch/fallback":"stub-api"}"#,
                ]
            ),
        ]
        s.h.server.setHarnesses(["kestrel": true])
        try await s.dispatch(.init(title: "Cross harness", brief: "limit"))
        try await s.runs(1)
        let server = s.h.server
        let stages = Locked<[String]>([])
        s.desk.fallbackCheckpoint = { stage in stages.withValue { $0.append(String(describing: stage)) } }
        let agent = try #require(s.thread(1))
        let piSession = try #require(server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
        let stalePiClient = try ExtensionClient(path: s.h.socketPath)
        defer { stalePiClient.closeConnection() }
        try stalePiClient.send(.helloAgent(agentID: agent.id))
        try await s.finishes(1)
        try await eventuallyOnMain("the worker completion report to commit") { s.thread(1)?.status == .done }
        // The scratch host normally lets test-process sockets stand in for an agent extension.
        // The fallback must now reject this registered connection using the real process binding.
        server.extensionPeerCheck = nil
        try await eventuallyOnMain("the cross-harness fallback to resolve") {
            s.record[1]?.model == "kestrel:scratch/fallback" || s.record[1]?.state == .needsYou || s.record[1]?.state == .failed
        }
        #expect(s.record[1]?.model == "kestrel:scratch/fallback" && s.thread(1)?.engine == .kestrel,
                "fallback stages: \(stages.current); work: \(String(describing: s.record[1]))")
        #expect(s.record[1]?.model == "kestrel:scratch/fallback")
        #expect(s.thread(1)?.engine == .kestrel)
        let newSession = try #require(server.state.tabs.first { $0.id == agent.tabID }?.layout.firstLeaf.sessionID)
        #expect(newSession != piSession)
        let fallbackText = "you now run on kestrel:scratch/fallback"
        do {
            try await eventually("the fallback continuation to enter the new harness") { @Sendable in
                guard case .snapshot(let snapshot) = try? await server.nativeThread(agentID: agent.id, request: .snapshot()) else { return false }
                return snapshot.queue?.items.contains { $0.text.contains(fallbackText) } == true
                    || snapshot.messages.contains { message in
                        message.role == "user" && message.blocks.contains { $0.text.contains(fallbackText) }
                    }
            }
        } catch {
            let live = await server.enqueueValue { @Sendable in
                guard let thread = server.rpcThread(forAgent: agent.id) else { return "thread missing" }
                return "servable=\(thread.isServable), running=\(thread.running), model=\(thread.model ?? "nil"), sequence=\(thread.turnSequence)"
            }
            let snapshot = try? await server.nativeThread(agentID: agent.id, request: .snapshot())
            let queued: [String]
            let messages: [String]
            if case .snapshot(let value)? = snapshot {
                queued = value.queue?.items.map(\.text) ?? []
                messages = value.messages.filter { $0.role == "user" }.flatMap(\.blocks).map(\.text)
            } else {
                queued = []
                messages = []
            }
            Issue.record("Fallback not admitted: work=\(String(describing: s.record[1])); \(live); queued=\(queued); userMessages=\(messages); stages=\(stages.current)")
            throw error
        }
        guard case .snapshot(let fallbackSnapshot) = try await server.nativeThread(agentID: agent.id, request: .snapshot()) else {
            Issue.record("missing new harness snapshot"); return
        }
        #expect(fallbackSnapshot.queue?.items.contains { $0.text.contains(fallbackText) } != true,
                "fallback still queued: \(fallbackSnapshot.queue?.items.map(\.text) ?? [])")
        #expect(fallbackSnapshot.messages.contains { message in
            message.role == "user" && message.blocks.contains { $0.text.contains(fallbackText) }
        }, "fallback was accepted but did not dispatch: running=\(fallbackSnapshot.running)")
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
        try await eventuallyOnMain("the restarted worker to be ready") { s.thread(1)?.status == .idle }
        await s.desk.tick()
        #expect(s.record[1]?.threadID == id && s.record[1]?.state == .working,
                "the confirmed follow-up remains assigned during restart grace")
        #expect(s.record[1]?.brief == nil && s.record[1]?.continuation == nil)
        #expect(s.record.updates.isEmpty)
    }

    @Test func restartDoesNotReplayAnUnconfirmedOpening() async throws {
        let s = try await Setup(seed: { lead, space in
            let work = try lead.add(.init(title: "Interrupted", brief: "Do not replay", spaceID: space), at: Date())
            _ = lead.claim(work, thread: AgentID(), branch: "orchestrator/interrupted", at: Date())
        })
        defer { s.stop() }
        try await s.settled(1, .failed)
        #expect(try await s.news("W1").contains("Delivery is uncertain"))
        #expect(s.record.startable.isEmpty && s.h.server.state.agents.count == 1)
    }

    @Test func startupQuestionDoesNotHoldDispatchAndStopWins() async throws {
        let stubModels = ModelListing(models: ["stub/model-a"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { stubModels }, environment: [
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#,
            "STUB_PI_MODEL_APIS": #"{"stub/model-a":"stub-api"}"#,
            "STUB_PI_STARTUP_CARD": "1",
            "STUB_PI_STARTUP_GATE": "wait",
        ])
        defer { s.stop() }
        // The card is global: the lead's own unanswered card blocks wake-news, so read the reason from the record.
        try Data().write(to: s.repo.appendingPathComponent("wait"))
        try await s.dispatch(.init(title: "One", brief: "stall"))
        try await s.settled(1, .needsYou)
        #expect(s.record[1]?.detail == "Asked you a question in its thread")
        try await s.dispatch(.init(title: "Two", brief: "stall"))
        try await s.settled(2, .needsYou)
        try await s.desk.stop(s.lead)
        #expect(s.record.work.map(\.state) == [.stopped, .stopped])
    }

    @Test func stopDuringCreateAndSlotWaitPreventsStaleCreationAndResumeClaimsFreshWorkers() async throws {
        let s = try await Setup()
        defer { s.stop() }
        // The first four creations hold every launch slot; W5 can only wait for one.
        let gate = Gate()
        let entered = Locked(0)
        let rejected = Locked(0)
        let reserved = Locked<[AgentID]>([])
        let create = Unchecked(value: try #require(s.h.server.onRemoteCreateAgent))
        s.h.server.onRemoteCreateAgent = { request, completion in
            let n = entered.withValue { $0 += 1; return $0 }
            if n <= 4 {
                if let id = request.agentID { reserved.withValue { $0.append(id) } }
                let done = Unchecked(value: completion)
                Task { await gate.wait(); create.value(request) { result in
                    if case .failure = result { rejected.withValue { $0 += 1 } }
                    done.value(result)
                } }
            } else {
                create.value(request, completion)
            }
        }
        _ = try await s.desk.perform(.dispatch(work: (1...5).map { .init(title: "Piece \($0)", brief: "stall") }), from: s.lead)
        try await eventuallyOnMain("four launches to reach creation", timeout: .seconds(30)) { entered.withValue { $0 } == 4 }
        try await eventuallyOnMain("W5 to wait for a slot", timeout: .seconds(30)) {
            s.record[5]?.state == .waiting && s.record[5]?.threadID == nil
        }
        try await s.desk.stop(s.lead)
        #expect(s.record[5]?.threadID == nil, "Stop during the slot wait releases the uncreated thread")
        gate.open()
        try await eventuallyOnMain("all four delayed callbacks to reject stale creation", timeout: .seconds(30)) { rejected.withValue { $0 } == 4 }
        #expect(entered.withValue { $0 } == 4, "the stopped wait never reaches creation")
        let oldIDs = Set(reserved.withValue { $0 })
        #expect(s.h.server.state.agents.count == 1, "Stop leaves no worker from a request that had not reached add-agent")
        #expect(s.h.server.state.agents.allSatisfy { !oldIDs.contains($0.id) }, "no stale worker is created for a held request")
        try await s.desk.resume(s.lead)
        for work in 1...5 {
            try await s.runs(work)
            try await eventuallyOnMain("W\(work)'s resumed opening to confirm", timeout: .seconds(30)) {
                s.record[work]?.state == .working && s.record[work]?.brief == nil
            }
        }
        let resumedIDs = Set(s.record.work.compactMap(\.threadID))
        #expect(resumedIDs.count == 5 && resumedIDs.isDisjoint(with: oldIDs), "Resume claims fresh workers for every stopped assignment")
        #expect(s.h.server.state.agents.count == 6, "only one worker per resumed assignment exists")
        #expect(s.record[5]?.state == .working)
    }

    @Test func stopCommitsAgainstAWorkerCreatedBeforeItsCallbackReturns() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let callbackEntered = Gate(), allowCreate = Gate(), workerCreated = Gate(), allowReturn = Gate(), callbackReturned = Gate()
        let create = Unchecked(value: try #require(s.h.server.onRemoteCreateAgent))
        let calls = Locked(0)
        let created = Locked(AgentID?.none)
        let returnedToDesk = Locked(false)
        s.h.server.onRemoteCreateAgent = { request, completion in
            calls.withValue { $0 += 1 }
            callbackEntered.open()
            let request = Unchecked(value: request)
            let returned = Unchecked(value: completion)
            Task { @MainActor in
                await allowCreate.wait()
                create.value(request.value) { result in
                    if case .success(let thread) = result {
                        created.withValue { $0 = thread }
                        workerCreated.open()
                    }
                    let answer = Unchecked(value: result)
                    Task { @MainActor in
                        await allowReturn.wait()
                        returned.value(answer.value)
                        returnedToDesk.withValue { $0 = true }
                        callbackReturned.open()
                    }
                }
            }
        }
        try await s.dispatch(.init(title: "Racing", brief: "stall"))
        try await bounded("create callback to launch") { await callbackEntered.wait() }

        let stopAtCommit = Gate(), allowStopCommit = Gate()
        s.desk.beforeStopCommit = {
            stopAtCommit.open()
            await allowStopCommit.wait()
        }
        let stopping = Task { try await s.desk.stop(s.lead) }
        try await bounded("Stop to reach its queued commit") { await stopAtCommit.wait() }
        allowCreate.open()
        try await bounded("worker creation to commit") { await workerCreated.wait() }
        let worker = try #require(created.withValue { $0 })
        #expect(s.h.server.state.agents.contains { $0.id == worker }, "the server has committed the worker while its callback is held")

        allowStopCommit.open()
        try await stopping.value
        try await eventuallyOnMain("Stop to stop the worker seen at commit") {
            s.h.server.queue.sync { s.h.server.rpcThread(forAgent: worker)?.running == false }
        }
        #expect(s.record[1]?.state == .stopped && s.record[1]?.threadID == worker,
                "the committed worker stays bound to the stopped row")
        #expect(returnedToDesk.withValue { $0 } == false, "the create callback has not returned yet")

        try await s.desk.resume(s.lead)
        #expect(calls.withValue { $0 } == 1, "Resume does not create a duplicate worker")
        allowReturn.open()
        try await bounded("the held create callback to return") { await callbackReturned.wait() }
        #expect(returnedToDesk.withValue { $0 })
        #expect(calls.withValue { $0 } == 1)
        #expect(s.record[1]?.threadID == worker && s.h.server.state.agents.contains { $0.id == worker },
                "the stopped worker is not orphaned when the callback returns")
    }

    @Test func stopAndResumeBeforeCreateRejectsStaleAgentAtCommit() async throws {
        let s = try await Setup()
        defer { s.stop() }
        let requested = Gate(), releaseFirst = Gate(), staleRejected = Gate()
        let create = Unchecked(value: try #require(s.h.server.onRemoteCreateAgent))
        let calls = Locked(0)
        let staleAgent = Locked(AgentID?.none)
        let staleBranch = Locked(String?.none)
        s.h.server.onRemoteCreateAgent = { request, completion in
            let call = calls.withValue { $0 += 1; return $0 }
            if call == 1 {
                staleAgent.withValue { $0 = request.agentID }
                staleBranch.withValue { $0 = request.worktreeBranch }
                requested.open()
                let req = Unchecked(value: request)
                let done = Unchecked(value: completion)
                Task { @MainActor in
                    await releaseFirst.wait()
                    create.value(req.value) { result in
                        if case .failure = result { staleRejected.open() }
                        done.value(result)
                    }
                }
            } else {
                create.value(request, completion)
            }
        }

        try await s.dispatch(.init(title: "Racing create", brief: "stall"))
        try await bounded("the first create request") { await requested.wait() }
        let old = try #require(staleAgent.withValue { $0 })
        try await s.desk.stop(s.lead)
        #expect(s.record[1]?.threadID == nil, "Stop releases the uncreated reservation")

        try await s.desk.resume(s.lead)
        try await s.runs(1)
        try await eventuallyOnMain("the resumed opening to be committed") { s.record[1]?.state == .working }
        let owned = try #require(s.record[1]?.threadID)
        #expect(owned != old, "Resume claims a fresh worker while the old callback is still waiting")
        #expect(s.thread(1)?.startedBy?.agentID == s.lead)

        releaseFirst.open()
        try await bounded("the stale add-agent commit to reject") { await staleRejected.wait() }
        try await eventuallyOnMain("only the resumed worker to remain") {
            s.h.server.state.agents.filter { $0.id != s.lead }.map(\.id) == [owned]
        }
        #expect(s.record[1]?.threadID == owned && s.record[1]?.state == .working)
        #expect(s.h.server.state.agents.count == 2, "the rejected creation leaves no unowned agent")
        if let branch = staleBranch.withValue({ $0 }) {
            let worktrees = try git(["worktree", "list", "--porcelain"], in: s.repo)
            #expect(!worktrees.contains("branch refs/heads/\(branch)"), "the rejected creation never reaches checkout preparation")
        } else {
            Issue.record("the stale request had no worktree branch to check")
        }
    }

    enum SettledOpening: CaseIterable, Equatable { case failed, succeeded }

    @Test(arguments: SettledOpening.allCases)
    func settledOpeningSurvivesRestartWithoutReplay(outcome: SettledOpening) async throws {
        let s = try await Setup()
        let openingAtCommit = Gate(), releaseOpening = Gate()
        defer {
            releaseOpening.open()
            s.stop()
        }
        s.desk.beforeOpeningCommit = { _ in
            openingAtCommit.open()
            await releaseOpening.wait()
        }
        try await s.dispatch(.init(title: "Interrupted opening", brief: "stall"))
        try await s.runs(1)
        try await bounded("opening confirmation to reach its commit") { await openingAtCommit.wait() }
        let thread = try #require(s.record[1]?.threadID)
        let stamp = Date().timeIntervalSince1970 * 1000
        let failure = outcome == .failed ? "529 overloaded during opening" : nil
        try await s.h.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == thread }) else { return }
            state.agents[index].status = .done
            state.agents[index].lastFailure = failure
            state.agents[index].completedAt = stamp
        }

        try s.restart()
        releaseOpening.open()
        switch outcome {
        case .failed:
            try await s.settled(1, .failed)
            #expect(s.record[1]?.detail.contains("529 overloaded during opening") == true)
            #expect(s.record[1]?.brief == nil, "a completed failing opening is confirmed before its failure is recorded")
        case .succeeded:
            try await s.settled(1, .inReview)
            #expect(s.record[1]?.brief == nil)
            try await eventuallyOnMain("the settled success completion to be acknowledged") { s.thread(1)?.seenCompletedAt == stamp }
            #expect(s.thread(1)?.seenCompletedAt == stamp)
        }
        #expect(s.record[1]?.threadID == thread, "restart keeps the same worker assignment")
        #expect(s.h.server.state.agents.count == 2, "recovery reports the settled opening without creating another worker")
        #expect(s.h.server.state.agents.first { $0.id == thread }?.lastFailure == failure)
    }

    @Test func missingReceiptFailsSafeWithNoDuplicate() async throws {
        let s = try await Setup()
        defer { s.stop() }
        // The callback answers without the server: no agent, no receipt. The claim must fail, never confirm.
        let returned = Locked(AgentID?.none)
        s.h.server.onRemoteCreateAgent = { [setup = Unchecked(value: s)] _, completion in
            let done = Unchecked(value: completion)
            Task { @MainActor in
                let thread = setup.value.record[1]?.threadID ?? AgentID()
                returned.withValue { $0 = thread }
                done.value(.success(thread))
            }
        }
        try await s.dispatch(.init(title: "Lost receipt", brief: "stall"))
        try await s.settled(1, .failed)
        #expect(returned.withValue { $0 } != nil, "the callback answered")
        #expect(s.record[1]?.threadID == nil, "no thread without a server behind it")
        #expect(s.record[1]?.detail.contains("Delivery is uncertain") == true)
        #expect(s.h.server.state.agents.count == 1, "nothing was created, nothing relaunches")
        #expect(s.record.startable.isEmpty)
    }

    @Test func exhaustedAdmissionSaveKeepsReceiptSupervisedAndStopReachable() async throws {
        let s = try await Setup()
        let allowCallback = Gate(), callbackReady = Gate(), callbackReturned = Gate()
        let openingReached = Gate(), releaseOpening = Gate(), restored = Gate()
        let stateDirectory = s.h.stateURL.deletingLastPathComponent()
        let originalMode = (try FileManager.default.attributesOfItem(atPath: stateDirectory.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0o700
        func setDirectoryMode(_ mode: Int) throws {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: stateDirectory.path)
        }
        defer {
            allowCallback.open()
            releaseOpening.open()
            try? setDirectoryMode(originalMode)
            s.stop()
        }
        let server = s.h.server
        let create = Unchecked(value: try #require(server.onRemoteCreateAgent))
        let calls = Locked(0)
        let created = Locked(AgentID?.none)
        server.onRemoteCreateAgent = { request, completion in
            calls.withValue { $0 += 1 }
            let done = Unchecked(value: completion)
            create.value(request) { result in
                if case .success(let thread) = result { created.withValue { $0 = thread } }
                let answer = Unchecked(value: result)
                callbackReady.open()
                Task { @MainActor in
                    await allowCallback.wait()
                    done.value(answer.value)
                    callbackReturned.open()
                }
            }
        }
        s.desk.beforeOpeningCommit = { _ in
            openingReached.open()
            await releaseOpening.wait()
        }

        try await s.dispatch(.init(title: "Admission save retry", brief: "stall"))
        try await bounded("the worker and receipt to be created") { await callbackReady.wait() }
        let worker = try #require(created.withValue { $0 })
        try setDirectoryMode(0o500)
        let checkpoints = Locked(0)
        let restoreError = Locked(String?.none)
        s.desk.leadSaveCheckpoint = { _ in
            let checkpoint = checkpoints.withValue { $0 += 1; return $0 }
            if checkpoint == 2 {
                do {
                    try setDirectoryMode(originalMode)
                    restored.open()
                } catch {
                    restoreError.withValue { $0 = String(describing: error) }
                }
            }
        }
        allowCallback.open()
        try await bounded("the create callback to return") { await callbackReturned.wait() }
        try await bounded("admission retries to exhaust and failure recording to resume writes") { await restored.wait() }
        try await eventuallyOnMain("uncertain admission to be recorded without failing the live worker") {
            s.record[1]?.state == .needsYou && s.record[1]?.detail.contains("Delivery is uncertain") == true
        }
        try await bounded("the retained startup receipt to reach its opening commit") { await openingReached.wait() }
        try await eventuallyOnMain("the lead reminder to be queued") { checkpoints.withValue { $0 >= 3 } }
        #expect(restoreError.withValue { $0 } == nil)
        #expect(checkpoints.withValue { $0 } == 3,
                "one exhausted admission save is followed by a warning save and its lead reminder")
        #expect(s.record[1]?.threadID == worker && s.record[1]?.brief != nil)
        #expect(await server.enqueueValue { @Sendable in server.rpcThread(forAgent: worker)?.running == true },
                "the still-running worker remains supervised instead of being marked failed")

        try await s.desk.stop(s.lead)
        #expect(s.record[1]?.state == .stopped && s.record[1]?.threadID == worker,
                "Stop reaches the worker whose receipt is being supervised")
        releaseOpening.open()
        try await eventually("Stop to end the exact supervised launch") { @Sendable in
            await server.enqueueValue { @Sendable in server.rpcThread(forAgent: worker)?.running != true }
        }
        try await s.desk.resume(s.lead)
        #expect(calls.withValue { $0 } == 1 && server.state.agents.count == 2,
                "Stop and Resume do not launch a duplicate worker")
        #expect(s.record[1]?.threadID == worker)
    }

    @Test func missingReceiptStopsOnlyTheStillOwnedLaunch() async throws {
        let gateDirectory = try makeScratchDirectory("orchestrator-no-receipt")
        let promptGate = gateDirectory.appendingPathComponent("release-opening")
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": promptGate.path])
        defer {
            try? Data().write(to: promptGate)
            s.stop()
            try? FileManager.default.removeItem(at: gateDirectory)
        }
        let server = s.h.server
        let create = Unchecked(value: try #require(server.onRemoteCreateAgent))
        let calls = Locked(0)
        let created = Locked(AgentID?.none)
        let discardedReceipt = Locked(false)
        server.onRemoteCreateAgent = { request, completion in
            calls.withValue { $0 += 1 }
            let done = Unchecked(value: completion)
            create.value(request) { result in
                let answer = Unchecked(value: result)
                Task { @MainActor in
                    if case .success(let thread) = answer.value {
                        created.withValue { $0 = thread }
                        discardedReceipt.withValue { $0 = server.takeStartupReceipt(for: thread) != nil }
                    }
                    done.value(answer.value)
                }
            }
        }

        try await s.dispatch(.init(title: "Missing real receipt", brief: "stall"))
        try await eventuallyOnMain("the missing receipt warning to be recorded") {
            s.record[1]?.state == .needsYou && s.record[1]?.detail.contains("Delivery is uncertain") == true
        }
        let worker = try #require(created.withValue { $0 })
        #expect(discardedReceipt.withValue { $0 }, "the server created the worker and its receipt, then the test removed that receipt")
        #expect(s.record[1]?.threadID == worker && s.record[1]?.brief != nil)
        try await eventually("the missing-receipt path to stop the exact owned worker") { @Sendable in
            await server.enqueueValue { @Sendable in server.rpcThread(forAgent: worker)?.stopRequested == true }
        }
        try Data().write(to: promptGate)
        try await eventually("the exact worker stop to settle") { @Sendable in
            await server.enqueueValue { @Sendable in server.rpcThread(forAgent: worker)?.running != true }
        }
        try await s.desk.stop(s.lead)
        try await s.desk.resume(s.lead)
        #expect(calls.withValue { $0 } == 1 && server.state.agents.count == 2,
                "missing receipt cannot leave an unattended worker or cause a relaunch")
        #expect(s.record[1]?.threadID == worker)
    }

    @Test func fastCompletionAcrossANewDeskEndsTheTurnAndAcksItsStamp() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try Data().write(to: s.repo.appendingPathComponent("wait"))
        try await s.dispatch(.init(title: "Fast", brief: "stall"))
        try await s.runs(1)
        let thread = try #require(s.record[1]?.threadID)
        let stamp = Date().timeIntervalSince1970 * 1000
        try await s.h.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == thread }) else { return }
            state.agents[index].status = .done
            state.agents[index].completedAt = stamp
        }
        // The build changes over with the opening unconfirmed; the completion lands on the new desk.
        s.h.server.orchestratorDesk = nil
        s.h.server.serveOrchestrators(s.hosting, tookOver: true)
        try await s.settled(1, .inReview)
        #expect(s.record[1]?.brief == nil, "the recovered turn consumes its brief")
        #expect(s.thread(1)?.seenCompletedAt == stamp, "exactly the consumed turn is acknowledged")
        #expect(s.h.server.state.agents.count == 2, "no duplicate worker")
    }

    @Test func adoptedOpeningAcrossHandoffEndsWithoutAStamp() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try Data().write(to: s.repo.appendingPathComponent("wait"))
        try await s.dispatch(.init(title: "Adopted", brief: "stall"))
        try await s.runs(1)
        let thread = try #require(s.record[1]?.threadID)
        // No completion recorded: only the handoff adopting the live turn can end it.
        s.h.server.orchestratorDesk = nil
        s.h.server.serveOrchestrators(s.hosting, tookOver: true)
        s.h.server.onOrchestratorTurnCompleted?(thread,
            OrchestratorTurnCompletion(turnSequence: nil, completedAt: nil, failure: nil,
                                       quotaExhaustion: false, assistantText: "Completed."))
        try await s.settled(1, .inReview)
        #expect(s.record[1]?.brief == nil)
        #expect(s.thread(1)?.seenCompletedAt == nil, "without a stamp nothing is acknowledged")
        #expect(s.h.server.state.agents.count == 2, "no duplicate worker")
    }

    @Test func completionEvidenceEndsAnOpeningTheHandoffNeverSawRunning() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try Data().write(to: s.repo.appendingPathComponent("wait"))
        try await s.dispatch(.init(title: "Unseen", brief: "stall"))
        // Creation without any status mail: the handoff sees an idle thread, never a live turn.
        try await eventuallyOnMain("W1 to claim", timeout: .seconds(30)) { s.record[1]?.threadID != nil }
        let id = try #require(s.record[1]?.threadID)
        try await eventuallyOnMain("W1's thread to start", timeout: .seconds(60)) {
            s.h.server.queue.sync { s.h.server.rpcThread(forAgent: id) != nil }
        }
        let stamp = Date().timeIntervalSince1970 * 1000
        try await s.h.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == id }) else { return }
            state.agents[index].completedAt = stamp
        }
        s.h.server.orchestratorDesk = nil
        s.h.server.serveOrchestrators(s.hosting, tookOver: true)
        s.h.server.onAgentStatus?(id, .done, nil)
        try await s.settled(1, .inReview)
        #expect(s.record[1]?.brief == nil)
        try await eventuallyOnMain("the recovered completion stamp to be acknowledged") { s.thread(1)?.seenCompletedAt == stamp }
        #expect(s.h.server.state.agents.count == 2, "no duplicate worker")
    }

    @Test func failedCompletionAcrossANewDeskFailsTheOpening() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try Data().write(to: s.repo.appendingPathComponent("wait"))
        try await s.dispatch(.init(title: "Failed fast", brief: "stall"))
        try await s.runs(1)
        let thread = try #require(s.record[1]?.threadID)
        let stamp = Date().timeIntervalSince1970 * 1000
        try await s.h.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == thread }) else { return }
            state.agents[index].status = .done
            state.agents[index].lastFailure = "boom"
            state.agents[index].completedAt = stamp
        }
        s.h.server.orchestratorDesk = nil
        s.h.server.serveOrchestrators(s.hosting, tookOver: true)
        try await s.settled(1, .failed)
        #expect(s.record[1]?.detail.contains("boom") == true)
        #expect(s.record[1]?.threadID == thread, "the worker thread stays for inspection")
        #expect(s.h.server.state.agents.count == 2, "nothing relaunches")
    }

    @Test func fastCompletionAcrossColdRestartEndsTheTurnWithoutReplay() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try Data().write(to: s.repo.appendingPathComponent("wait"))
        try await s.dispatch(.init(title: "Cold", brief: "stall"))
        try await eventuallyOnMain("W1 to claim", timeout: .seconds(30)) { s.record[1]?.threadID != nil }
        let id = try #require(s.record[1]?.threadID)
        try await eventuallyOnMain("W1's thread to start", timeout: .seconds(60)) {
            s.h.server.queue.sync { s.h.server.rpcThread(forAgent: id) != nil }
        }
        let stamp = Date().timeIntervalSince1970 * 1000
        try await s.h.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == id }) else { return }
            state.agents[index].completedAt = stamp
        }
        try s.restart()
        await s.desk.tick()
        try await s.settled(1, .inReview)
        #expect(s.record[1]?.brief == nil)
        #expect(s.record[1]?.threadID == id, "the same thread, not a relaunch")
        #expect(s.h.server.state.agents.count == 2, "no duplicate worker")
    }

    @Test func persistedProviderLimitBeatsCompletionStampAfterColdRestart() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try Data().write(to: s.repo.appendingPathComponent("wait"))
        try await s.dispatch(.init(title: "Limited opening", brief: "stall"))
        try await eventuallyOnMain("W1's claimed thread to start") {
            guard let id = s.record[1]?.threadID else { return false }
            return s.h.server.queue.sync { s.h.server.rpcThread(forAgent: id) != nil }
        }
        let worker = try #require(s.record[1]?.threadID)
        let stamp = Date().timeIntervalSince1970 * 1000
        try await s.h.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == worker }) else { return }
            state.agents[index].status = .done
            state.agents[index].lastFailure = "provider rate limit: HTTP 429"
            state.agents[index].completedAt = stamp
        }

        try s.restart()
        await s.desk.tick()
        try await s.settled(1, .needsYou)
        #expect(s.record[1]?.brief == nil, "the opening is no longer pending after the failure is recorded")
        #expect(s.record[1]?.detail == OrchestratorText.limitUnmoved)
        #expect(s.record[1]?.threadID == worker && s.thread(1)?.seenCompletedAt != stamp,
                "the failure is surfaced without acknowledging it as a completed turn")
        #expect(s.h.server.state.agents.count == 2, "restart does not open a duplicate worker")
    }

    @Test func persistedProviderLimitAcrossHandoffSurfacesNeedsYou() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try Data().write(to: s.repo.appendingPathComponent("wait"))
        try await s.dispatch(.init(title: "Limited opening", brief: "stall"))
        try await eventuallyOnMain("W1's claimed thread to start") {
            guard let id = s.record[1]?.threadID else { return false }
            return s.h.server.queue.sync { s.h.server.rpcThread(forAgent: id) != nil }
        }
        let worker = try #require(s.record[1]?.threadID)
        let stamp = Date().timeIntervalSince1970 * 1000
        try await s.h.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == worker }) else { return }
            state.agents[index].status = .done
            state.agents[index].lastFailure = "provider rate limit: HTTP 429"
            state.agents[index].completedAt = stamp
        }

        s.h.server.orchestratorDesk = nil
        s.h.server.serveOrchestrators(s.hosting, tookOver: true)
        try await s.settled(1, .needsYou)
        #expect(s.record[1]?.brief == nil, "the failed opening is cleared before it asks for help")
        #expect(s.record[1]?.detail == OrchestratorText.limitUnmoved)
        #expect(s.record[1]?.threadID == worker && s.h.server.state.agents.count == 2,
                "handoff keeps the committed thread and creates no duplicate")
    }

    @Test func freshDeskDoesNotFailAnOpeningWithALiveTurn() async throws {
        let s = try await Setup(environment: ["STUB_PI_PROMPT_GATE": "wait"])
        defer { s.stop() }
        try Data().write(to: s.repo.appendingPathComponent("wait"))
        try await s.dispatch(.init(title: "Live", brief: "Say hello"))
        try await s.runs(1)
        // A new desk on the live server, without a handoff: its tick must adopt the live turn, never fail it.
        s.h.server.orchestratorDesk = nil
        s.h.server.serveOrchestrators(s.hosting)
        await s.desk.tick()
        #expect(s.record[1]?.isPending == true, "the live opening stays pending, not failed")
        let path = try #require(s.thread(1)?.worktreePath)
        try Data().write(to: URL(fileURLWithPath: path).appendingPathComponent("wait"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
    }

    enum FallbackReceiptMutation: CaseIterable, Equatable { case approvalRevoked, assignmentChanged, leadStopped }

    @Test(arguments: FallbackReceiptMutation.allCases)
    func fallbackContinuationRechecksOwnerAtPeerReceipt(mutation: FallbackReceiptMutation) async throws {
        let catalog = ModelListing(models: ["stub/model-a", "stub/model-b", "anthropic/claude-opus-4-5"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog }, environment: [
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#,
            "STUB_PI_MODEL_APIS": #"{"stub/model-a":"stub-api"}"#,
        ]) { lead, _ in
            lead.fallbackModels = ["anthropic/claude-opus-4-5"]
        }
        defer { s.stop() }
        try await s.dispatch(.init(title: "Revocable fallback", brief: "limit"))
        try await s.runs(1)
        let server = s.h.server
        let id = try #require(s.thread(1)?.id)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: id))
        try await s.finishes(1)
        try await eventuallyOnMain("the approved fallback to be queued") {
            s.record[1]?.model == "anthropic/claude-opus-4-5" && s.record[1]?.isPending == true
        }
        let box = Unchecked(value: worker)
        guard case .message(let deliveryID, let text, _) = try await blocking({ try box.value.readReply(timeout: .seconds(10)) }) else {
            Issue.record("missing fallback delivery"); return
        }
        #expect(text.contains("you now run on anthropic/claude-opus-4-5"))
        let countBefore = await server.enqueueValue { @Sendable in server.rpcThread(forAgent: id)?.history.count ?? 0 }

        switch mutation {
        case .approvalRevoked:
            _ = try await s.desk.perform(.setFallbacks(models: []), from: s.lead)
        case .assignmentChanged:
            _ = try await s.desk.perform(.finish(work: 1, outcome: .needsYou, note: "Assignment changed"), from: s.lead)
        case .leadStopped:
            try await s.desk.stop(s.lead)
        }

        try worker.send(.peerMessageReceived(agentID: id, deliveryID: deliveryID))
        try await eventuallyOnMain("the revoked fallback to stay out of the worker history") {
            server.queue.sync {
                let thread = server.rpcThread(forAgent: id)
                return !((thread?.running) ?? false) && (thread?.history.count ?? countBefore) == countBefore
            }
        }
        switch mutation {
        case .approvalRevoked:
            try await s.settled(1, .needsYou)
            #expect(s.record[1]?.detail.localizedCaseInsensitiveContains("revoked") == true)
        case .assignmentChanged:
            #expect(s.record[1]?.state == .needsYou && s.record[1]?.detail == "Assignment changed",
                    "the changed assignment remains untouched")
        case .leadStopped:
            #expect(s.record[1]?.state == .stopped)
        }
    }

    enum FallbackAdmissionMutation: CaseIterable, Equatable { case approvalRevoked, leadStopped, stopResumed, unchanged }

    @Test(arguments: FallbackAdmissionMutation.allCases)
    func fallbackContinuationRechecksOwnerAtQueueAdmission(mutation: FallbackAdmissionMutation) async throws {
        let catalog = ModelListing(models: ["stub/model-a", "stub/model-b", "anthropic/claude-opus-4-5"], defaultModel: "stub/model-a")
        let s = try await Setup(modelCatalog: { catalog }, environment: [
            "STUB_PI_MODEL": #"{"provider":"stub","id":"model-a"}"#,
            "STUB_PI_MODEL_APIS": #"{"stub/model-a":"stub-api"}"#,
        ]) { lead, _ in
            lead.fallbackModels = ["anthropic/claude-opus-4-5"]
        }
        defer { s.stop() }
        try await s.dispatch(.init(title: "Revocable fallback", brief: "limit"))
        try await s.runs(1)
        let server = s.h.server
        let id = try #require(s.thread(1)?.id)
        let worker = try ExtensionClient(path: s.h.socketPath)
        defer { worker.closeConnection() }
        try worker.send(.helloAgent(agentID: id))
        try await s.finishes(1)
        let box = Unchecked(value: worker)
        guard case .message(let deliveryID, let text, _) = try await blocking({ try box.value.readReply(timeout: .seconds(40)) }) else {
            Issue.record("missing fallback delivery"); return
        }
        #expect(text.contains("you now run on anthropic/claude-opus-4-5"))

        let resumeAdmission = Locked<(() -> Void)?>(nil)
        try await server.enqueue { @Sendable in
            server.rpcThread(forAgent: id)?.beforePrompt = { resume in resumeAdmission.withValue { $0 = resume } }
        }
        try worker.send(.peerMessageReceived(agentID: id, deliveryID: deliveryID))
        try await eventuallyOnMain("fallback to reach queue admission", timeout: .seconds(30)) { resumeAdmission.current != nil }
        let historyCount = server.queue.sync { server.rpcThread(forAgent: id)?.history.count ?? 0 }

        switch mutation {
        case .approvalRevoked:
            _ = try await s.desk.perform(.setFallbacks(models: []), from: s.lead)
        case .leadStopped:
            try await s.desk.stop(s.lead)
        case .stopResumed:
            try await s.desk.stop(s.lead)
            try await s.desk.resume(s.lead)
        case .unchanged:
            break
        }
        try await server.enqueue { @Sendable in resumeAdmission.current?() }

        switch mutation {
        case .approvalRevoked:
            try await s.settled(1, .needsYou)
            #expect(s.record[1]?.detail.localizedCaseInsensitiveContains("revoked") == true)
        case .leadStopped:
            #expect(s.record[1]?.state == .stopped)
        case .stopResumed:
            #expect(!s.record.stopped && s.record[1]?.state == .stopped)
        case .unchanged:
            try await eventually("the unchanged fallback to dispatch") { @Sendable in
                guard case .snapshot(let snapshot) = try? await server.nativeThread(agentID: id, request: .snapshot()) else { return false }
                return !snapshot.running && snapshot.queue?.items.contains { $0.text.contains("you now run on anthropic/claude-opus-4-5") } != true
                    && snapshot.messages.contains(where: { message in
                        message.blocks.contains(where: { $0.text.contains("you now run on anthropic/claude-opus-4-5") })
                    })
            }
        }
        if mutation != .unchanged {
            try await eventuallyOnMain("revoked fallback to stay out of worker history") {
                server.queue.sync { (server.rpcThread(forAgent: id)?.history.count ?? 0) == historyCount }
            }
        }
    }
    /// A worker without `gh` auth pushes its branch and ends its turn naming no pull request; the
    /// Orchestrator opens it afterwards. The poll keeps watching the in-review worker, so the
    /// externally opened pull request is still discovered.
    @Test func anInReviewWorkersExternallyOpenedPullRequestIsDiscoveredByThePoll() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        #expect(s.h.server.lastAssistantText(worker.id)?.contains("github.com") != true, "the worker never named a pull request")
        #expect(s.record[1]?.pullRequest == nil)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 21)
        let opened = Locked(false)
        let queries = Locked(0)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == worker.worktreePath else { return nil }
            queries.withValue { $0 += 1 }
            guard opened.current else { return nil }
            return ThreadPullRequest(ref: ref, state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        await links.poll()
        #expect(queries.withValue { $0 } == 2, "authoritative absence keeps watching")
        #expect(s.record[1]?.pullRequest == nil)

        opened.withValue { $0 = true }
        await links.poll()

        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 21 }
        #expect(queries.withValue { $0 } == 3)
        #expect(links.links[worker.id]?.ref.number == 21)
        #expect(s.record.reviewStage(for: 1, agents: s.h.server.state.agents) == .awaitingReview)
    }

    /// The checkout's branch no longer matches the generated branch the work was dispatched with
    /// (renamed or switched outside Shepherd, recorded on the thread). Discovery follows the
    /// checkout's actual HEAD, not the stale recorded branch.
    @Test func aRenamedBranchsPullRequestIsMatchedByItsActualHead() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let generated = try #require(s.record[1]?.branch)
        let renamedPath = try #require(worker.worktreePath)
        _ = try git(["switch", "-qc", "feature/refunds"], in: URL(fileURLWithPath: renamedPath))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeOriginalBranch = state.agents[index].worktreeBranch
            state.agents[index].worktreeBranch = "feature/refunds"
            state.agents[index].checkout = AgentCheckout(branch: "feature/refunds", changedFiles: 0)
        }
        #expect(generated != "feature/refunds")
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 22)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == worker.worktreePath else { return nil }
            return ThreadPullRequest(ref: ref, state: .open, headRefName: "feature/refunds", headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()

        try await eventuallyOnMain("renamed PR linked") { s.record[1]?.pullRequest?.number == 22 }
        #expect(links.links[worker.id]?.headRefName == "feature/refunds")
    }

    /// Who opened the pull request doesn't matter: found merged without ever being seen open, or
    /// moving from open to merged, the work settles as merged and its clean thread closes.
    @Test func externallyMergedPullRequestsSettleTheirWork() async throws {
        let s = try await Setup()
        defer { s.stop() }
        // Hold both reports until after the merge observation, then acknowledge
        // the exact batch delivered to the lead.
        try await s.mailStatus(.working)
        try await s.dispatch(.init(title: "Direct", brief: "Say hello"), .init(title: "Transition", brief: "Say hello"))
        try await s.finishes(1)
        try await s.finishes(2)
        try await s.settled(1, .inReview)
        try await s.settled(2, .inReview)
        let first = try #require(s.thread(1)), second = try #require(s.thread(2))
        let firstPath = try #require(first.worktreePath), secondPath = try #require(second.worktreePath)
        let firstBranch = first.worktreeBranch ?? "", secondBranch = second.worktreeBranch ?? ""
        let states = Locked([firstPath: PullRequestState.merged, secondPath: PullRequestState.open])
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard let state = states.withValue({ $0[cwd] }) else { return nil }
            let direct = cwd == firstPath
            let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: direct ? 31 : 32)
            return ThreadPullRequest(ref: ref, state: state, headRefName: direct ? firstBranch : secondBranch)
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()

        try await s.settled(1, .merged)
        try await eventuallyOnMain("PR linked") { s.record[2]?.pullRequest?.number == 32 }
        #expect(s.record[2]?.state == .inReview)
        #expect(s.thread(1) != nil, "the merge alone does not acknowledge the report")
        #expect(Set(s.record.updates.map(\.work)) == [1, 2])
        try await s.mailStatus(.done)
        let batch = try await s.news("W1")
        #expect(batch.contains("W2"))
        try await eventuallyOnMain("batch acknowledged") { s.record.updates.isEmpty }
        try await eventuallyOnMain("merged thread closed") { s.thread(1) == nil }
        try await eventuallyOnMain("checkout removed") { !FileManager.default.fileExists(atPath: firstPath) }

        states.withValue { $0[secondPath] = .merged }
        await links.poll()

        try await s.settled(2, .merged)
        #expect(s.record[1]?.pullRequest?.merged == true && s.record[2]?.pullRequest?.merged == true)
    }

    /// The lead opens a worker's pull request in its own turn (`gh pr create` for a worker without
    /// auth). When the lead rests, workers with none recorded are asked too — not at the next poll.
    @Test func theLeadsTurnDiscoversPullRequestsOpenedOutsideWorkersTurns() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 41)
        s.h.server.servePullRequestLinks(.init(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == worker.worktreePath else { return nil }
            return ThreadPullRequest(ref: ref, state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil }))
        try await s.mailStatus(.working)
        try await s.mailStatus(.done)

        try await eventuallyOnMain("PR linked at lead rest") { s.record[1]?.pullRequest?.number == 41 }
    }

    /// Only a change listens to GitHub: a research checkout's merged pull request is read as the
    /// thread's own link, but never attached to the work and never settles it.
    @Test func aResearchWorkersPullRequestIsNeverAttachedOrSettled() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Look into it", brief: "Say hello", kind: .research),
                             .init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.finishes(2)
        try await s.settled(1, .done)
        try await s.settled(2, .inReview)
        let research = try #require(s.thread(1)), change = try #require(s.thread(2))
        let researchPath = try #require(research.worktreePath), changePath = try #require(change.worktreePath)
        let researchBranch = research.worktreeBranch ?? "", changeBranch = change.worktreeBranch ?? ""
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            if cwd == researchPath {
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 51),
                                         state: .merged, headRefName: researchBranch)
            }
            guard cwd == changePath else { return nil }
            return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 52),
                                     state: .open, headRefName: changeBranch, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[2]?.pullRequest?.number == 52 }

        // Chained behind both callbacks: when it lands, the research callback has run too.
        s.desk.pullRequestSeen(change.id, ThreadPullRequest(
            ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 52),
            state: .open, headRefName: changeBranch, headRefOid: "def"))
        try await eventuallyOnMain("second sighting recorded") { s.record[2]?.pullRequest?.head == "def" }
        #expect(links.links[research.id]?.state == .merged, "the thread's own link is still read")
        #expect(s.record[1]?.pullRequest == nil && s.record[1]?.state == .done)
    }

    /// A slow gh must not hold each lead-rest lookup behind the last: both workers are asked before
    /// either answers.
    @Test func leadRestAsksWatchedWorkersAtOnce() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "One", brief: "Say hello"), .init(title: "Two", brief: "Say hello"))
        try await s.finishes(1)
        try await s.finishes(2)
        try await s.settled(1, .inReview)
        try await s.settled(2, .inReview)
        let first = try #require(s.thread(1)), second = try #require(s.thread(2))
        let firstPath = try #require(first.worktreePath), secondPath = try #require(second.worktreePath)
        let entered = Locked(0)
        let gate = Gate()
        s.h.server.servePullRequestLinks(.init(closeOnMerge: { false }, lookup: { cwd in
            let number = cwd == firstPath ? 61 : cwd == secondPath ? 62 : nil
            guard let number else { return nil }
            entered.withValue { $0 += 1 }
            await gate.wait()
            let branch = cwd == firstPath ? (first.worktreeBranch ?? "") : (second.worktreeBranch ?? "")
            return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: number),
                                     state: .open, headRefName: branch, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil }))
        try await s.mailStatus(.working)
        try await s.mailStatus(.done)

        try await eventuallyOnMain("both workers asked") { entered.current == 2 }
        gate.open()
        try await eventuallyOnMain("both linked") {
            s.record[1]?.pullRequest?.number == 61 && s.record[2]?.pullRequest?.number == 62
        }
    }

    /// As moveThreadToCheckout leaves a thread moved to the main checkout: its own branch fields
    /// gone, the work's recorded branch stale. The stale branch never qualifies it for watching.
    @Test func aStaleRecordedBranchDoesNotQualifyAMovedThread() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = nil
            state.agents[index].worktreePath = nil
            state.agents[index].worktreeBase = nil
            state.agents[index].checkout = nil
        }
        #expect(s.record[1]?.branch != nil)
        let calls = Locked(0)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            if cwd == path { calls.withValue { $0 += 1 } }
            return nil
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        for _ in 0..<3 { await links.poll() }
        #expect(calls.withValue { $0 } == 1, "looked up once, never watched")
    }

    /// A checkout on its base is asked once, like any thread; a renamed feature branch beside it is
    /// asked every pass.
    @Test func aCheckoutOnItsBaseIsNotPolledAgain() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Based", brief: "Say hello"), .init(title: "Featured", brief: "Say hello"))
        try await s.finishes(1)
        try await s.finishes(2)
        try await s.settled(1, .inReview)
        try await s.settled(2, .inReview)
        let first = try #require(s.thread(1)), second = try #require(s.thread(2))
        let firstPath = try #require(first.worktreePath), secondPath = try #require(second.worktreePath)
        // Real switches, so the host's own checkout reads agree with the records below.
        _ = try git(["switch", "-qc", "w1-base"], in: URL(fileURLWithPath: firstPath))
        _ = try git(["switch", "-qc", "feature/refunds"], in: URL(fileURLWithPath: secondPath))
        try await s.h.server.commitStateOffQueue { state in
            let a = try #require(state.agents.firstIndex { $0.id == first.id })
            state.agents[a].worktreeBranch = "w1-base"
            state.agents[a].worktreeBase = "origin/w1-base"
            state.agents[a].checkout = AgentCheckout(branch: "w1-base", changedFiles: 0)
            let b = try #require(state.agents.firstIndex { $0.id == second.id })
            state.agents[b].worktreeBranch = "feature/refunds"
            state.agents[b].worktreeBase = "origin/main"
            state.agents[b].checkout = AgentCheckout(branch: "feature/refunds", changedFiles: 0)
        }
        let calls = Locked([firstPath: 0, secondPath: 0])
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            calls.withValue { $0[cwd, default: 0] += 1 }
            return nil
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        await links.poll()
        let counts = calls.withValue { $0 }
        #expect(counts[firstPath] == 1 && counts[secondPath] == 2)
    }

    /// gh answers for the checkout asked in: moved while the lookup runs, the answer belongs to
    /// nobody and is discarded, never recorded or attached.
    @Test func aLookupAnsweredAfterAMoveIsDiscarded() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 71)
        let entered = Locked(false)
        let gate = Gate()
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            entered.withValue { $0 = true }
            await gate.wait()
            return ThreadPullRequest(ref: ref, state: .open, headRefName: branch, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        let pass = Task { await links.poll() }
        try await eventuallyOnMain("lookup under way") { entered.current }
        // The move's effect on what the lookup reads: the thread's checkout is elsewhere now.
        let repo = s.repo.path
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = nil
            state.agents[index].worktreePath = nil
            state.agents[index].worktreeBase = nil
            state.agents[index].checkout = nil
            let tab = try #require(state.tabs.firstIndex { $0.id == worker.tabID })
            guard case .leaf(var pane) = state.tabs[tab].layout else {
                Issue.record("worker tab is not a single leaf")
                return
            }
            pane.cwd = repo
            state.tabs[tab].layout = .leaf(pane)
        }
        gate.open()
        await pass.value
        #expect(links.links[worker.id] == nil)
        #expect(s.record[1]?.pullRequest == nil)
    }

    /// A rate limit is a failure like any other: budgeted retries, then the poll rests.
    @Test func rateLimitedLookupsRestWithinBudget() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let calls = Locked(0)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            throw PullRequestLookupFailure(status: 1, said: "API rate limit exceeded for user ID 1.", elsewhere: nil)
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        for _ in 0..<7 { await links.poll() }
        #expect(calls.withValue { $0 } == 4)
    }

    /// A closed pull request in review stays closed until the lead acts: asked once, then left alone.
    @Test func aClosedPullRequestInReviewIsNotAskedAboutAgain() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        let calls = Locked(0)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 73)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            return ThreadPullRequest(ref: ref, state: .closed, headRefName: branch, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        for _ in 0..<3 { await links.poll() }
        #expect(calls.withValue { $0 } == 1)
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.availability == .closed }
        #expect(s.record[1]?.state == .inReview)
        #expect(s.record.reviewStage(for: 1, agents: s.h.server.state.agents) == .closed)
    }

    /// An unrelated closure must not silence the poll: the owned open pull request keeps
    /// asking, and its eventual merge still settles.
    @Test func anUnrelatedClosureDoesNotSuppressTheOwnedPullRequest() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        // 0: the owned pull request opens; 1: an unrelated closure; 2: the owned merge.
        let phase = Locked(0)
        let calls = Locked(0)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            switch phase.current {
            case 0:
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100),
                                         state: .open, headRefName: branch, headRefOid: "abc")
            case 1:
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 101),
                                         state: .closed, headRefName: "other", headRefOid: "def")
            default:
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100),
                                         state: .merged, headRefName: branch, headRefOid: "abc")
            }
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 100 }
        phase.withValue { $0 = 1 }
        await links.poll()
        try await eventuallyOnMain("unrelated closure cached") { links.links[worker.id]?.ref.number == 101 }
        phase.withValue { $0 = 2 }
        await links.poll()
        try await s.settled(1, .merged)
        #expect(calls.withValue { $0 } == 3)
    }

    /// Polls, rests and turn ends share one failure budget: under rate limiting the worker is
    /// asked four times in total no matter how the triggers interleave. The stub counts at entry and
    /// a failure lands without suspending, so the count proves the budget state; an explicit refresh
    /// still asks, and its answer puts the worker back under watch.
    @Test func automaticPathsShareOneFailureBudget() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        // 0: rate limited; 1: the pull request opened.
        let mode = Locked(0)
        let calls = Locked(0)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 75)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            if mode.current == 0 { throw PullRequestLookupFailure(status: 1, said: "API rate limit exceeded.", elsewhere: nil) }
            return ThreadPullRequest(ref: ref, state: .open, headRefName: branch, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)

        await links.poll()
        #expect(calls.withValue { $0 } == 1)

        try await s.finishesNextTurn(1, text: "quota-budget-retry")
        try await eventuallyOnMain("turn's lookup landed") { calls.current == 2 }

        try await s.mailStatus(.working)
        try await s.mailStatus(.done)
        try await eventuallyOnMain("rest's lookup landed") { calls.current == 3 }

        await links.poll()
        #expect(calls.withValue { $0 } == 4)

        // Past the budget every automatic path rests, however it is triggered.
        try await s.mailStatus(.working)
        try await s.mailStatus(.done)
        try await s.finishesNextTurn(1, text: "quota-budget-exhausted")
        await links.poll()
        #expect(calls.withValue { $0 } == 4)

        await links.refresh(worker.id)
        #expect(calls.withValue { $0 } == 5, "an explicit refresh always asks")
        mode.withValue { $0 = 1 }
        await links.refresh(worker.id)
        #expect(calls.withValue { $0 } == 6)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 75 }
        #expect(calls.withValue { $0 } == 7)
    }

    /// gh answers for the feature branch while the thread switches to base in the same directory:
    /// the cwd check passes, but the answer names a checkout it left, so it is discarded — never
    /// recorded, attached or settled. A later feature answer still records.
    @Test func anAnswerForABranchLeftForBaseIsDiscarded() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let feature = worker.worktreeBranch ?? ""
        // 1: the stale merged answer; 2: a later feature answer.
        let phase = Locked(1)
        let calls = Locked(0)
        let entered = Locked(false)
        let gate = Gate()
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            if phase.current == 2 {
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 72),
                                         state: .open, headRefName: "feature/pickup", headRefOid: "def")
            }
            entered.withValue { $0 = true }
            await gate.wait()
            return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 71),
                                     state: .merged, headRefName: feature, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        let pass = Task { await links.poll() }
        try await eventuallyOnMain("lookup under way") { entered.current }
        _ = try git(["switch", "-qc", "w1-base"], in: URL(fileURLWithPath: path))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "w1-base"
            state.agents[index].worktreeBase = "origin/w1-base"
            state.agents[index].checkout = AgentCheckout(branch: "w1-base", changedFiles: 0)
        }
        gate.open()
        await pass.value
        #expect(links.links[worker.id] == nil)
        #expect(s.record[1]?.pullRequest == nil && s.record[1]?.state == .inReview)

        _ = try git(["switch", "-qc", "feature/pickup"], in: URL(fileURLWithPath: path))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "feature/pickup"
            state.agents[index].worktreeBase = "origin/main"
            state.agents[index].checkout = AgentCheckout(branch: "feature/pickup", changedFiles: 0)
        }
        phase.withValue { $0 = 2 }
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 72 }
        #expect(calls.withValue { $0 } == 2)
    }

    /// A base branch's own pull request (nightly to master, say) matches the checkout sitting on
    /// it — but it is not the worker's work. The thread keeps the generic link; the work neither
    /// attaches nor settles, through the first poll and a turn end alike.
    @Test func aBaseHeadsOwnMergedPullRequestNeverSettlesItsWorker() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        _ = try git(["switch", "-qc", "w1-base"], in: URL(fileURLWithPath: path))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "w1-base"
            state.agents[index].worktreeBase = "origin/w1-base"
            state.agents[index].checkout = AgentCheckout(branch: "w1-base", changedFiles: 0)
        }
        let calls = Locked(0)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 81)
        let completions = Locked<[OrchestratorTurnCompletion]>([])
        let previousCompletion = s.h.server.onOrchestratorTurnCompleted
        s.h.server.onOrchestratorTurnCompleted = { id, completion in
            previousCompletion?(id, completion)
            if id == worker.id { completions.withValue { $0.append(completion) } }
        }
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            return ThreadPullRequest(ref: ref, state: .merged, headRefName: "w1-base", headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("link read") { links.links[worker.id]?.state == .merged }
        #expect(s.record[1]?.pullRequest == nil && s.record[1]?.state == .inReview)

        let before = try #require(s.record[1]?.updatedAt)
        try await s.finishesNextTurn(1, text: "base-branch-turn")
        try await eventuallyOnMain("exact worker completion delivered") { completions.current.count == 1 }
        // A real repeat turn dips through working again first. Check the automatic lookup and exact completion note separately.
        try await eventuallyOnMain("turn's lookup landed") { calls.current == 2 }
        try await eventuallyOnMain("turn completion recorded without attaching the base pull request") {
            s.record[1]?.updatedAt != before && s.record[1]?.state == .inReview
        }
        #expect(calls.withValue { $0 } == 2, "both entries attempted, neither attached")
        #expect(s.record[1]?.pullRequest == nil && s.record[1]?.state == .inReview)
        #expect(s.thread(1) != nil && FileManager.default.fileExists(atPath: path))
    }

    /// The lookup asks on feature A and answers merged for it, but the checkout has switched to
    /// feature B in the same directory meanwhile. The thread keeps the generic link; the work
    /// neither attaches nor settles. A later answer for B still attaches.
    @Test func aDelayedMergedResultAfterASwitchToAnotherFeatureDoesNotSettle() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let feature = worker.worktreeBranch ?? ""
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].checkout = AgentCheckout(branch: feature, changedFiles: 0)
        }
        // 1: the stale merged answer for A; 2: a later answer for B.
        let phase = Locked(1)
        let calls = Locked(0)
        let entered = Locked(false)
        let gate = Gate()
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            if phase.current == 2 {
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 82),
                                         state: .open, headRefName: "feature/pickup", headRefOid: "def")
            }
            entered.withValue { $0 = true }
            await gate.wait()
            return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 83),
                                     state: .merged, headRefName: feature, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        let pass = Task { await links.poll() }
        try await eventuallyOnMain("lookup under way") { entered.current }
        _ = try git(["switch", "-qc", "feature/pickup"], in: URL(fileURLWithPath: path))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "feature/pickup"
            state.agents[index].worktreeBase = "origin/main"
            state.agents[index].checkout = AgentCheckout(branch: "feature/pickup", changedFiles: 0)
        }
        gate.open()
        await pass.value
        #expect(links.links[worker.id]?.headRefName == feature)
        #expect(s.record[1]?.pullRequest == nil && s.record[1]?.state == .inReview)
        #expect(s.thread(1) != nil && FileManager.default.fileExists(atPath: path))

        phase.withValue { $0 = 2 }
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 82 }
        #expect(calls.withValue { $0 } == 2)
        // The stale merged answer never settled: settlement is irreversible, so a live thread here
        // proves it.
        #expect(s.record[1]?.state == .inReview)
        #expect(s.thread(1) != nil && FileManager.default.fileExists(atPath: path))
    }

    /// Past the failure budget the poll rests — but an explicit refresh always asks, and its
    /// authoritative answer puts the worker back under watch.
    @Test func anExplicitRefreshRecoversAnExhaustedBudget() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        // 0: gh unreachable; 1: authoritatively none; 2: the pull request opened.
        let mode = Locked(0)
        let calls = Locked(0)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 74)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            switch mode.current {
            case 0: throw URLError(.notConnectedToInternet)
            case 1: return nil
            default:
                return ThreadPullRequest(ref: ref, state: .open, headRefName: branch, headRefOid: "abc")
            }
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        for _ in 0..<7 { await links.poll() }
        #expect(calls.withValue { $0 } == 4)
        await links.poll()
        #expect(calls.withValue { $0 } == 4, "budget exhausted")

        mode.withValue { $0 = 1 }
        await links.refresh(worker.id)
        #expect(calls.withValue { $0 } == 5, "an explicit refresh always asks")
        await links.poll()
        #expect(calls.withValue { $0 } == 6, "its answer puts the worker back under watch")
        mode.withValue { $0 = 2 }
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 74 }
    }

    /// The lookup asks on feature A and finds nothing, but the checkout has switched to feature B in
    /// the same directory meanwhile. The stale absence is discarded — the thread keeps its link for A
    /// and the work keeps its exact previously owned pull request. A later answer for B still attaches.
    @Test func aStaleNilAfterASameCheckoutSwitchIsDiscarded() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let feature = worker.worktreeBranch ?? ""
        // 0: the open pull request for A; 1: the stale absence; 2: a later answer for B.
        let phase = Locked(0)
        let entered = Locked(false)
        let gate = Gate()
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            switch phase.current {
            case 0:
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 91),
                                         state: .open, headRefName: feature, headRefOid: "abc")
            case 1:
                entered.withValue { $0 = true }
                await gate.wait()
                return nil
            default:
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 92),
                                         state: .open, headRefName: "feature/pickup", headRefOid: "def")
            }
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 91 }

        phase.withValue { $0 = 1 }
        let pass = Task { await links.poll() }
        try await eventuallyOnMain("lookup under way") { entered.current }
        _ = try git(["switch", "-qc", "feature/pickup"], in: URL(fileURLWithPath: path))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "feature/pickup"
            state.agents[index].worktreeBase = "origin/main"
            state.agents[index].checkout = AgentCheckout(branch: "feature/pickup", changedFiles: 0)
        }
        gate.open()
        await pass.value
        #expect(links.links[worker.id]?.ref.number == 91, "the stale absence discards, keeping A's link")
        #expect(s.record[1]?.pullRequest?.number == 91 && s.record[1]?.state == .inReview)

        phase.withValue { $0 = 2 }
        await links.poll()
        try await eventuallyOnMain("B's PR linked") { s.record[1]?.pullRequest?.number == 92 }
    }

    /// The lookup asks on feature A and answers a pull request naming no head, but the checkout has
    /// switched to feature B in the same directory meanwhile. An empty head cannot attach or settle
    /// another branch, so the answer is discarded — the thread keeps its link and the work keeps its
    /// exact previously owned pull request.
    @Test func anEmptyHeadAfterASameCheckoutSwitchCannotAttach() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let feature = worker.worktreeBranch ?? ""
        // 0: the open pull request for A; 1: the headless answer; 2: a later answer for B.
        let phase = Locked(0)
        let entered = Locked(false)
        let gate = Gate()
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            switch phase.current {
            case 0:
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 91),
                                         state: .open, headRefName: feature, headRefOid: "abc")
            case 1:
                entered.withValue { $0 = true }
                await gate.wait()
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 93),
                                         state: .open, headRefOid: "zzz")
            default:
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 92),
                                         state: .open, headRefName: "feature/pickup", headRefOid: "def")
            }
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 91 }

        phase.withValue { $0 = 1 }
        let pass = Task { await links.poll() }
        try await eventuallyOnMain("lookup under way") { entered.current }
        _ = try git(["switch", "-qc", "feature/pickup"], in: URL(fileURLWithPath: path))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "feature/pickup"
            state.agents[index].worktreeBase = "origin/main"
            state.agents[index].checkout = AgentCheckout(branch: "feature/pickup", changedFiles: 0)
        }
        gate.open()
        await pass.value
        #expect(links.links[worker.id]?.ref.number == 91, "the headless answer discards, keeping A's link")
        #expect(s.record[1]?.pullRequest?.number == 91 && s.record[1]?.state == .inReview)

        phase.withValue { $0 = 2 }
        await links.poll()
        try await eventuallyOnMain("B's PR linked") { s.record[1]?.pullRequest?.number == 92 }
    }

    /// A merge of the exact previously owned pull request settles wherever the checkout is: recorded
    /// open, switched to another feature, then seen merged, the work settles and the new checkout stays.
    @Test func aRecordedMergesSettlementSurvivesASwitch() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let feature = worker.worktreeBranch ?? ""
        let merged = Locked(false)
        s.h.server.servePullRequestLinks(.init(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 94)
            if merged.current {
                return ThreadPullRequest(ref: ref, state: .merged, headRefName: feature, headRefOid: "abc")
            }
            return ThreadPullRequest(ref: ref, state: .open, headRefName: feature, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil }))
        await s.h.server.pullRequestLinks?.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 94 }

        _ = try git(["switch", "-qc", "feature/pickup"], in: URL(fileURLWithPath: path))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "feature/pickup"
            state.agents[index].worktreeBase = "origin/main"
            state.agents[index].checkout = AgentCheckout(branch: "feature/pickup", changedFiles: 0)
        }
        merged.withValue { $0 = true }
        await s.h.server.pullRequestLinks?.poll()

        try await s.settled(1, .merged)
        #expect(s.record[1]?.pullRequest?.merged == true)
        #expect(s.thread(1) != nil, "the merge alone does not acknowledge the report")
        try await s.quietLead()
        try await eventuallyOnMain("switched checkout flagged") { s.record[1]?.retirementIssue != nil }
        #expect(s.thread(1)?.id == worker.id)
        #expect(try GitWorktree.identity(at: path).branch == "feature/pickup")
    }

    /// A lookup that fails with a closure cached may hide a replacement: the poll keeps asking until
    /// GitHub answers, then records what it says — a new pull request, or the confirmed closure.
    @Test(arguments: [false, true])
    func aStaleClosureIsRecheckedUntilGitHubAnswers(replaced: Bool) async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "A", brief: "Say hello"))
        try await s.runs(1)
        let worker = try #require(s.thread(1))
        var closed = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 9),
                                       state: .closed, headRefName: worker.worktreeBranch ?? "", headRefOid: "old")
        closed.checks = .passed
        let replacement = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 10),
                                            state: .open, headRefName: worker.worktreeBranch ?? "", headRefOid: "new")
        var answer: ThreadPullRequest? = closed
        var calls = 0
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == worker.worktreePath else { return nil }
            calls += 1
            guard let answer else { throw URLError(.notConnectedToInternet) }
            return answer
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("prior closure") { s.record[1]?.pullRequest?.checks == .passed }
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        answer = nil
        try await s.finishesNextTurn(1, text: "stale-closure-refresh")
        try await eventuallyOnMain("completion lookup landed") { calls == 3 }
        try await s.settled(1, .inReview)
        let before = calls
        await links.poll()
        try await eventuallyOnMain("stale readiness cleared") { s.record[1]?.pullRequest?.checks == nil }
        #expect(s.record.reviewStage(for: 1, agents: []) == .closed)
        #expect(calls == before + 1)
        #expect(links.links[worker.id]?.state == .closed)
        answer = replaced ? replacement : closed
        await links.poll()
        try await eventuallyOnMain("confirmed branch PR") { s.record[1]?.pullRequest == answer?.orchestratorPull }
        #expect(calls == before + 2)
        await links.poll()
        #expect(calls == before + (replaced ? 3 : 2))
    }

    /// Stopping the lead fences its workers' watch: the poll asks no more until it resumes, while an
    /// ordinary open link keeps polling throughout.
    @Test func aStoppedLeadRestsAndResumesItsWatch() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let workerCalls = Locked(0)
        let ordinaryCalls = Locked(0)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            if cwd == path {
                workerCalls.withValue { $0 += 1 }
                throw URLError(.notConnectedToInternet)
            }
            ordinaryCalls.withValue { $0 += 1 }
            return ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 8), state: .open)
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        #expect(workerCalls.current == 1 && ordinaryCalls.current == 1)

        try await s.h.server.stopOrchestrator(s.lead)
        await links.poll()
        #expect(workerCalls.current == 1, "a stopped lead is not watched")
        #expect(ordinaryCalls.current == 2, "ordinary open links still poll")

        try await s.h.server.resumeOrchestrator(s.lead)
        await links.poll()
        #expect(workerCalls.current == 2, "resuming watches again")
        #expect(ordinaryCalls.current == 3)
    }

    /// Cancelling a pass stops it asking: threads past the cancelled lookup wait for the next pass,
    /// which asks them again.
    @Test func aCancelledPassStopsAskingButTheNextPollRecovers() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let workerCalls = Locked(0)
        let ordinaryCalls = Locked(0)
        let gated = Locked(false)
        let entered = Locked(false)
        let gate = Gate()
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            if cwd == path {
                workerCalls.withValue { $0 += 1 }
                return nil
            }
            ordinaryCalls.withValue { $0 += 1 }
            if gated.current {
                entered.withValue { $0 = true }
                await gate.wait()
            }
            return ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 8), state: .open)
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        #expect(workerCalls.current == 1 && ordinaryCalls.current == 1)

        gated.withValue { $0 = true }
        let pass = Task { await links.poll() }
        try await eventuallyOnMain("lookup under way") { entered.current }
        pass.cancel()
        gate.open()
        await pass.value
        #expect(workerCalls.current == 1, "the cancelled pass never reached the worker")
        #expect(ordinaryCalls.current == 2)

        gated.withValue { $0 = false }
        await links.poll()
        #expect(workerCalls.current == 2, "the next pass asks again")
        #expect(ordinaryCalls.current == 3)
    }

    /// An empty head never settles what it can't name: an unrelated merged answer attaches to
    /// nothing, settles nothing and retires nothing — even on the branch it was heard on. A merge
    /// of the exact recorded pull request still settles.
    @Test func anUnrelatedEmptyHeadMergeNeitherAttachesNorSettlesNorRetires() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        s.h.server.servePullRequestLinks(.init(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100),
                                     state: .open, headRefName: branch, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil }))
        await s.h.server.pullRequestLinks?.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 100 }

        // Unrelated: another number and address, naming no head — heard on the branch itself.
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(
            ref: ForgeItemRef(kind: .pullRequest, repo: "acme/other", number: 999),
            state: .merged, headRefOid: "zzz"))
        // Chained behind it: when this links, the unrelated merge has been heard too.
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(
            ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 101),
            state: .open, headRefName: branch, headRefOid: "def"))
        try await eventuallyOnMain("waiter linked or wrongly settled") {
            s.record[1]?.pullRequest?.number == 101 || s.record[1]?.state == .merged
        }
        #expect(s.record[1]?.pullRequest?.number == 101)
        #expect(s.record[1]?.state == .inReview)
        #expect(s.thread(1) != nil && FileManager.default.fileExists(atPath: path))

        // The exception: a merge of the exact recorded pull request still settles, naming its head.
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(
            ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 101),
            state: .merged, headRefName: branch, headRefOid: "def"))
        try await s.settled(1, .merged)
        #expect(s.thread(1) != nil, "the merge alone does not acknowledge the report")
        try await s.quietLead()
        try await eventuallyOnMain("merged thread closed") { s.thread(1) == nil }
    }

    /// A merge of the exact recorded pull request settles wherever the checkout is — even after a
    /// switch to base: confirmed identity passes the base-switch discard, which still refuses every
    /// new unrelated link.
    @Test func aRecordedMergeAfterASwitchToBaseStillSettles() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let feature = worker.worktreeBranch ?? ""
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100)
        // 0: the recorded open pull request; 1: its delayed merge, answered on the old branch.
        let phase = Locked(0)
        let entered = Locked(false)
        let gate = Gate()
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            if phase.current == 0 {
                return ThreadPullRequest(ref: ref, state: .open, headRefName: feature, headRefOid: "abc")
            }
            entered.withValue { $0 = true }
            await gate.wait()
            return ThreadPullRequest(ref: ref, state: .merged, headRefName: feature, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 100 }

        phase.withValue { $0 = 1 }
        let pass = Task { await links.poll() }
        try await eventuallyOnMain("lookup under way") { entered.current }
        _ = try git(["switch", "-qc", "w1-base"], in: URL(fileURLWithPath: path))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "w1-base"
            state.agents[index].worktreeBase = "origin/w1-base"
            state.agents[index].checkout = AgentCheckout(branch: "w1-base", changedFiles: 0)
        }
        gate.open()
        await pass.value
        #expect(links.links[worker.id]?.state == .merged, "confirmed identity passes the discard")
        try await s.settled(1, .merged)
        #expect(s.thread(1) != nil, "the merge alone does not acknowledge the report")
        try await s.quietLead()
        try await eventuallyOnMain("switched checkout flagged") { s.record[1]?.retirementIssue != nil }
        #expect(s.thread(1)?.id == worker.id)
        #expect(try GitWorktree.identity(at: path).branch == "w1-base")
    }

    /// One checkout's cached answer serves only its branch: a thread that left it reuses neither a
    /// stale nil nor a headless answer about another branch. What names its head still shares.
    @Test func aCachedAnswerIsReusedOnlyOnItsOwnBranch() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.runs(1)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        // An ordinary thread in the worker's checkout, on record on another branch.
        let space = try #require(s.h.server.state.spaces.first)
        let other = AgentID()
        let pane = LeafPane(cwd: path, agentID: other)
        let tab = Tab(spaceID: space.id, order: 1, layout: .leaf(pane))
        try await s.h.server.addAgent(Agent(id: other, name: "Guest", spaceID: space.id, tabID: tab.id, paneID: pane.id), withTab: tab)
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == other })
            state.agents[index].worktreeBranch = "feature/other"
            state.agents[index].worktreePath = path
            state.agents[index].checkout = AgentCheckout(branch: "feature/other", changedFiles: 0)
        }
        // 0: a named answer both threads share; 1: a stale nil only the worker may read.
        let phase = Locked(0)
        let calls = Locked(0)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            if phase.current == 0 {
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 50),
                                         state: .open, headRefName: "other", headRefOid: "abc")
            }
            return nil
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        #expect(calls.withValue { $0 } == 1, "one checkout asks once")
        #expect(links.links[worker.id]?.ref.number == 50)
        #expect(links.links[other]?.ref.number == 50, "what names its head still shares")
        #expect(s.record[1]?.pullRequest == nil, "not the worker's branch, not attached")

        phase.withValue { $0 = 1 }
        calls.withValue { $0 = 0 }
        await links.poll()
        #expect(calls.withValue { $0 } == 1, "the reuse asks nothing more")
        #expect(links.links[worker.id] == nil)
        #expect(s.record[1]?.pullRequest == nil)
        #expect(links.links[other]?.ref.number == 50, "the stale nil discards, keeping the link")
    }

    /// A newer concurrent cached answer is validated against the asked branch before adoption,
    /// including nil: the guest's explicit refresh records its nil while the worker's poll
    /// lookup waits, and the worker's completion must discard it — B never erases A.
    @Test func aConcurrentNilForAnotherBranchNeverErasesThisOnesLink() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.runs(1)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let feature = worker.worktreeBranch ?? ""
        // 0: the worker's pull request; 1: the guest's concurrent nil.
        let phase = Locked(0)
        let calls = Locked(0)
        let gate = Gate()
        let entered = Locked(false)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            calls.withValue { $0 += 1 }
            if phase.current == 0 {
                var link = ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100),
                                             state: .open, headRefName: feature, headRefOid: "abc")
                link.checks = .passed
                return link
            }
            // The poll's lookup arrives first and waits; the refresh answers meanwhile.
            if !entered.withValue({ $0 }) {
                entered.withValue { $0 = true }
                await gate.wait()
            }
            return nil
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.checks == .passed }
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        // An ordinary thread in the worker's checkout, on record on another branch.
        let space = try #require(s.h.server.state.spaces.first)
        let other = AgentID()
        let pane = LeafPane(cwd: path, agentID: other)
        let tab = Tab(spaceID: space.id, order: 1, layout: .leaf(pane))
        try await s.h.server.addAgent(Agent(id: other, name: "Guest", spaceID: space.id, tabID: tab.id, paneID: pane.id), withTab: tab)
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == other })
            state.agents[index].worktreeBranch = "feature/other"
            state.agents[index].worktreePath = path
            state.agents[index].checkout = AgentCheckout(branch: "feature/other", changedFiles: 0)
        }
        // A second turn's statuses reach the checkout monitor after the guest joined, so it
        // corrects the guest back to live; once that correction lands, re-planting holds —
        // no status follows to correct it again.
        try await s.finishesNextTurn(1, text: "checkout-monitor-refresh")
        try await s.settled(1, .inReview)
        try await eventuallyOnMain("monitor corrected the guest") {
            s.h.server.state.agents.first { $0.id == other }?.checkout?.branch == feature
        }
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == other })
            state.agents[index].worktreeBranch = "feature/other"
            state.agents[index].checkout = AgentCheckout(branch: "feature/other", changedFiles: 0)
        }
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == s.lead })
            var lead = try #require(state.agents[index].orchestrator)
            try lead.markReview(1, head: "abc", action: .verifying, evidence: "Build", proof: nil, at: Date(timeIntervalSince1970: 1_700_000_000))
            state.agents[index].orchestrator = lead
        }
        await links.poll()
        #expect(links.links[other]?.ref.number == 100, "what names its head still shares")

        phase.withValue { $0 = 1 }
        calls.withValue { $0 = 0 }
        async let polling: () = links.poll()
        try await eventuallyOnMain("poll lookup waiting") { entered.withValue { $0 } }
        await links.refresh(other)
        gate.open()
        await polling
        #expect(calls.withValue { $0 } == 2, "the poll and the refresh ask; the poll's second read reuses")
        // Chained behind any absence, flipping checks visibly without disturbing the mark: when
        // it lands, the concurrent answer has been heard too.
        s.desk.pullRequestSeen(worker.id, {
            var link = ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100),
                                         state: .open, headRefName: feature, headRefOid: "abc")
            link.checks = .failed
            return link
        }())
        try await eventuallyOnMain("waiter flipped checks") { s.record[1]?.pullRequest?.checks == .failed }
        #expect(links.links[worker.id]?.ref.number == 100, "the concurrent nil never erases the link")
        #expect(s.record[1]?.pullRequest?.number == 100)
        #expect(s.record[1]?.reviewMark?.action == .verifying, "the concurrent nil clears nothing")
        #expect(links.links[other] == nil, "the guest keeps its own answer")
    }

    /// A nil answer heard after the checkout left its branch must not clear the work: the desk
    /// carries the callback-time checkout through the noting wait and rejects the late mutation.
    @Test func aDelayedNilHeardAfterASwitchDoesNotClearThroughTheNotingWait() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let feature = worker.worktreeBranch ?? ""
        s.h.server.servePullRequestLinks(.init(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            var link = ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100),
                                         state: .open, headRefName: feature, headRefOid: "abc")
            link.checks = .passed
            return link
        }, removeWorktreeAgent: { _ in nil }))
        await s.h.server.pullRequestLinks?.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.checks == .passed }
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == s.lead })
            var lead = try #require(state.agents[index].orchestrator)
            // Fixed clock: the mutation re-runs to commit, and wall time would never converge.
            try lead.markReview(1, head: "abc", action: .verifying, evidence: "Build", proof: nil, at: Date(timeIntervalSince1970: 1_700_000_000))
            state.agents[index].orchestrator = lead
        }

        // T1 revokes through the noting chain, suspending on its save; T2's absence waits behind it
        // while the checkout switches underneath.
        s.desk.pullRequestLookupFailed(worker.id)
        s.desk.pullRequestSeen(worker.id, nil)
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "feature/pickup"
            state.agents[index].worktreeBase = "origin/main"
            state.agents[index].checkout = AgentCheckout(branch: "feature/pickup", changedFiles: 0)
        }
        try await eventuallyOnMain("revoked") { s.record[1]?.pullRequest?.checks == nil }
        // Chained behind both, flipping checks visibly without disturbing the mark: when it lands,
        // the stale absence has been heard too.
        s.desk.pullRequestSeen(worker.id, {
            var link = ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100),
                                         state: .open, headRefName: "feature/pickup", headRefOid: "abc")
            link.checks = .passed
            return link
        }())
        try await eventuallyOnMain("waiter flipped checks") { s.record[1]?.pullRequest?.checks == .passed }
        #expect(s.record[1]?.pullRequest?.number == 100 && s.record[1]?.state == .inReview)
        #expect(s.record[1]?.reviewMark?.action == .verifying, "the late nil cleared nothing")
    }

    /// Without branch proof nothing sticks: an unrelated empty-head open attaches nothing and
    /// replaces nothing, and the same identity merged settles and retires nothing — before or
    /// after a switch. Only a later sighting that names the owned branch attaches.
    @Test func unrelatedEmptyHeadCallbacksWithoutProofNeitherAttachNorSettle() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        s.h.server.servePullRequestLinks(.init(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100),
                                     state: .open, headRefName: branch, headRefOid: "abc")
        }, removeWorktreeAgent: { _ in nil }))
        await s.h.server.pullRequestLinks?.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 100 }
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == s.lead })
            var lead = try #require(state.agents[index].orchestrator)
            // Fixed clock: the mutation re-runs to commit, and wall time would never converge.
            try lead.markReview(1, head: "abc", action: .verifying, evidence: "Build", proof: nil, at: Date(timeIntervalSince1970: 1_700_000_000))
            state.agents[index].orchestrator = lead
        }

        // No proof anywhere: attaching would replace the identity and kill the mark.
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(
            ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 999),
            state: .open, headRefOid: "zzz"))
        // Chained behind it, flipping checks visibly on the same head: when it lands, the
        // unproven open ran first — and the mark it would have killed is still there.
        s.desk.pullRequestSeen(worker.id, {
            var link = ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100),
                                         state: .open, headRefName: branch, headRefOid: "abc")
            link.checks = .passed
            return link
        }())
        try await eventuallyOnMain("waiter flipped checks") { s.record[1]?.pullRequest?.checks == .passed }
        #expect(s.record[1]?.pullRequest?.number == 100, "the unproven open attached nothing")
        #expect(s.record[1]?.reviewMark?.action == .verifying, "the unproven open replaced nothing")
        #expect(s.record[1]?.state == .inReview)

        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(
            ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 999),
            state: .merged, headRefOid: "zzz"))
        _ = try git(["switch", "-qc", "feature/pickup"], in: URL(fileURLWithPath: path))
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == worker.id })
            state.agents[index].worktreeBranch = "feature/pickup"
            state.agents[index].worktreeBase = "origin/main"
            state.agents[index].checkout = AgentCheckout(branch: "feature/pickup", changedFiles: 0)
        }
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(
            ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 999),
            state: .merged, headRefOid: "zzz"))
        // Chained behind both merges: when it links, both have been heard too.
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(
            ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 103),
            state: .open, headRefName: "feature/pickup", headRefOid: "ghi"))
        try await eventuallyOnMain("waiter linked or wrongly settled") {
            s.record[1]?.pullRequest?.number == 103 || s.record[1]?.state == .merged
        }
        #expect(s.record[1]?.pullRequest?.number == 103, "the unproven merges settled nothing")
        #expect(s.record[1]?.state == .inReview)
        #expect(s.thread(1) != nil && FileManager.default.fileExists(atPath: path), "nothing retired")
    }

    /// Without a named match nothing attaches, replaces or settles: an empty-head open for a
    /// new identity leaves the recorded one alone, and the same identity merged naming another
    /// branch settles nothing. The thread's own link still reads both answers.
    @Test func withoutANamedMatchNothingAttachesReplacesOrSettles() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "Refunds", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let worker = try #require(s.thread(1))
        let path = try #require(worker.worktreePath)
        let branch = worker.worktreeBranch ?? ""
        let owned = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 100)
        let other = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 999)
        // 0: the owned open pull request; 1: an empty-head open for another identity;
        // 2: that identity merged, naming another branch.
        let phase = Locked(0)
        let hosting = PullRequestLinkHosting(closeOnMerge: { false }, lookup: { cwd in
            guard cwd == path else { return nil }
            switch phase.current {
            case 0:
                return ThreadPullRequest(ref: owned, state: .open, headRefName: branch, headRefOid: "abc")
            case 1:
                return ThreadPullRequest(ref: other, state: .open, headRefOid: "zzz")
            default:
                return ThreadPullRequest(ref: other, state: .merged, headRefName: "feature/other", headRefOid: "zzz")
            }
        }, removeWorktreeAgent: { _ in nil })
        let links = s.h.server.servePullRequestLinks(hosting)
        await links.poll()
        try await eventuallyOnMain("PR linked") { s.record[1]?.pullRequest?.number == 100 }
        try await s.h.server.commitStateOffQueue { state in
            let index = try #require(state.agents.firstIndex { $0.id == s.lead })
            var lead = try #require(state.agents[index].orchestrator)
            // Fixed clock: the mutation re-runs to commit, and wall time would never converge.
            try lead.markReview(1, head: "abc", action: .verifying, evidence: "Build", proof: nil, at: Date(timeIntervalSince1970: 1_700_000_000))
            state.agents[index].orchestrator = lead
        }

        phase.withValue { $0 = 1 }
        await links.poll()
        #expect(links.links[worker.id]?.ref.number == 999, "the thread's link reads the sighting")
        // Chained behind it, flipping checks visibly on the owned head: when it lands, the
        // headless open ran first — and the mark it would have killed is still there.
        s.desk.pullRequestSeen(worker.id, {
            var link = ThreadPullRequest(ref: owned, state: .open, headRefName: branch, headRefOid: "abc")
            link.checks = .passed
            return link
        }())
        try await eventuallyOnMain("waiter flipped checks") { s.record[1]?.pullRequest?.checks == .passed }
        #expect(s.record[1]?.pullRequest?.number == 100, "the headless open attached nothing")
        #expect(s.record[1]?.reviewMark?.action == .verifying, "the headless open replaced nothing")

        phase.withValue { $0 = 2 }
        await links.poll()
        #expect(links.links[worker.id]?.state == .merged, "the thread's link reads the merge")
        // Chained behind it, naming the owned branch: when it links, the foreign merge ran first.
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(
            ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 101),
            state: .open, headRefName: branch, headRefOid: "def"))
        try await eventuallyOnMain("waiter linked or wrongly settled") {
            s.record[1]?.pullRequest?.number == 101 || s.record[1]?.state == .merged
        }
        #expect(s.record[1]?.pullRequest?.number == 101, "the foreign merge settled nothing")
        #expect(s.record[1]?.state == .inReview)
        #expect(s.thread(1) != nil && FileManager.default.fileExists(atPath: path), "nothing retired")
    }

    @Test func concurrentWorkerUpdatesCoalesceIntoOneLeadWakeAndPreserveExactOnceAcrossRestart() async throws {
        let s = try await Setup()
        defer { s.stop() }
        // Keep the coalescing window generous enough that both concurrent worker completions land in one batch.
        s.desk.wakeCoalesceDelay = .milliseconds(400)
        try await s.dispatch(.init(title: "Alpha", brief: "Say hello", kind: .research),
                             .init(title: "Beta", brief: "Say hello", kind: .research))
        try await s.runs(1)
        try await s.runs(2)
        try await s.finishes(1)
        try await s.finishes(2)
        let coalesced = try await s.news("finished a turn")
        #expect(coalesced.hasPrefix(OrchestratorText.reportOpening))
        #expect(coalesced.contains("W1 “Alpha”") && coalesced.contains("W2 “Beta”"))
        try await eventuallyOnMain("coalesced updates acknowledged") { s.record.updates.isEmpty }
        let box = Unchecked(value: s.mail)
        #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil,
                "coalesced workers must not trigger a second wake")

        // Across a restart, a pre-reserved update replays exact-once while a newer decision update
        // is preserved and delivered separately without being lost.
        try await s.mailStatus(.working)
        try await s.dispatch(.init(title: "Gamma", brief: "Say hello", kind: .research),
                             .init(title: "Delta", brief: "stall", kind: .research))
        try await s.runs(3)
        try await s.runs(4)
        try await s.finishes(3)
        try await s.settled(3, .done)
        let deltaThread = try #require(s.thread(4)?.id)
        let leadID = s.lead
        let op1 = UUID()
        let now = Date()
        try await s.updateHost {
            try await s.h.server.commitStateOffQueue { state in
                guard let i = state.agents.firstIndex(where: { $0.id == leadID }),
                      var lead = state.agents[i].orchestrator else { return }
                _ = OrchestratorWake.reserve(&lead, reconcile: false, newID: op1)
                lead.needsPerson(deltaThread, "Pick target branch", tellLead: true, at: now)
                state.agents[i].orchestrator = lead
            }
        }
        try await s.mailStatus(.done)
        let first = try await s.news("W3 “Gamma”")
        #expect(first.contains("W3 “Gamma”") && !first.contains("Pick target branch"))
        let second = try await s.news("Pick target branch")
        #expect(second.contains("W4 “Delta” needs the person:") && second.contains("Pick target branch"))
        try await eventuallyOnMain("both restart updates acknowledged") { s.record.updates.isEmpty }
        #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil,
                "no duplicate wake after exact-once replay")
    }

    @Test func overlappingLeadRestedRunsTrailingPassOverLatestState() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.dispatch(.init(title: "First", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        let firstThread = try #require(s.thread(1))
        let firstPath = try #require(firstThread.worktreePath)
        let firstBranch = firstThread.worktreeBranch ?? ""

        let enteredFirst = Locked(false)
        let releaseFirst = Locked(false)
        let refreshedPaths = Locked<[String]>([])
        let links = s.h.server.servePullRequestLinks(.init(closeOnMerge: { false }, lookup: { cwd in
            refreshedPaths.withValue { $0.append(cwd) }
            if cwd == firstPath {
                enteredFirst.withValue { $0 = true }
                let deadline = Date().addingTimeInterval(5)
                while !releaseFirst.current && Date() < deadline {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return ThreadPullRequest(ref: ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 1),
                                         state: .open, headRefName: firstBranch, headRefOid: "head1")
            }
            return nil
        }, removeWorktreeAgent: { _ in nil }))
        _ = links

        // Trigger first leadRested pass and wait until it is inside the PR lookup for W1.
        try await s.mailStatus(.working)
        try await s.mailStatus(.done)
        try await eventuallyOnMain("first leadRested entered PR lookup") { enteredFirst.current }

        // While first leadRested is still in flight, dispatch and settle W2, then trigger a second leadRested.
        try await s.dispatch(.init(title: "Second", brief: "Say hello"))
        try await s.finishes(2)
        try await s.settled(2, .inReview)
        let secondPath = try #require(s.thread(2)?.worktreePath)
        try await s.mailStatus(.working)
        try await s.mailStatus(.done)

        // Release the first lookup: the coalesced trailing pass MUST refresh W2's checkout too.
        releaseFirst.withValue { $0 = true }
        try await eventuallyOnMain("trailing leadRested refreshed W2") {
            refreshedPaths.current.contains(secondPath)
        }
    }

    @Test func reconcileDuringInFlightTellDoesNotLeakIntoLaterNonReconcileWake() async throws {
        let s = try await Setup()
        defer { s.stop() }
        try await s.mailStatus(.working)
        try await s.dispatch(.init(title: "A", brief: "Say hello"), .init(title: "B", brief: "Say hello"))
        try await s.finishes(1)
        try await s.settled(1, .inReview)
        try await s.finishes(2)
        try await s.settled(2, .inReview)

        // Hold W1 in awaitingAttention (open PR, not reminded) and clear W1's news so only W2 has news.
        let t1 = try #require(s.thread(1))
        let ref1 = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 11)
        s.desk.pullRequestSeen(t1.id, ThreadPullRequest(ref: ref1, state: .open, headRefName: t1.worktreeBranch ?? "", headRefOid: "h1"))
        try await eventuallyOnMain("PR 11 linked") { s.record[1]?.pullRequest?.number == 11 }
        let leadID = s.lead
        try await s.h.server.commitStateOffQueue { state in
            guard let i = state.agents.firstIndex(where: { $0.id == leadID }),
                  var lead = state.agents[i].orchestrator else { return }
            lead.updates.removeAll { $0.work == 1 }
            state.agents[i].orchestrator = lead
        }

        // Start an in-flight tell for W2, then call tell(reconcile: true) while it is in flight.
        s.desk.wakeCoalesceDelay = .milliseconds(50)
        try await s.mailStatus(.done)
        await MainActor.run { s.desk.tell(leadID, reconcile: true) }
        let news = try await s.news("W2 “B”")
        #expect(news.contains("W2 “B”"))
        try await eventuallyOnMain("W2 acknowledged") { s.record.updates.isEmpty }

        // A subsequent non-reconcile tell must NOT emit an unintended reminder for W1.
        await MainActor.run { s.desk.tell(leadID, reconcile: false) }
        let box = Unchecked(value: s.mail)
        #expect((try? await blocking({ try box.value.readReply(timeout: .milliseconds(300)) })) == nil,
                "leaked reconcile flag must not trigger an unrequested reminder")
    }
}
