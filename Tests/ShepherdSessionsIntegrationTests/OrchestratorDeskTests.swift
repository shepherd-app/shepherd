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

        init() async throws {
            try StubPi.installAsEngine()
            h = try ScratchServer.fresh()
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

        func mailStatus(_ status: AgentStatus) async throws {
            try mail.send(.setAgentStatus(agentID: lead, status: status))
            try await eventuallyOnMain("lead status") { self.h.server.state.agents.first { $0.id == self.lead }?.status == status }
        }

        func stop(keepFiles: Bool = false) {
            reporters.values.forEach { $0.closeConnection() }
            mail.closeConnection()
            h.stop(keepFiles: keepFiles)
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
        let s = try await Setup()
        defer { s.stop() }
        let lead = s.lead
        try await s.h.server.commitStateOffQueue { state in
            guard let index = state.agents.firstIndex(where: { $0.id == lead }) else { return }
            // The first is the limited provider's own: it can't help.
            state.agents[index].orchestrator?.fallbackModels = ["stub/model-b", "anthropic/claude-sonnet"]
        }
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
        guard case .message(let lost, _, _) = try await blocking({ try box.value.readReply(timeout: .seconds(30)) }) else {
            Issue.record("missing delivery"); return
        }
        let pending = s.record.updates
        let operation = try #require(pending.first?.deliveryID)
        s.mail.closeConnection()
        let replacement = try ExtensionClient(path: s.h.socketPath)
        defer { replacement.closeConnection() }
        try replacement.send(.helloAgent(agentID: s.lead))
        try replacement.send(.peerMessageReceived(agentID: s.lead, deliveryID: lost))
        try await s.updateHost {}
        let receiver = Unchecked(value: replacement)
        guard case .message(let second, _, _) = try await blocking({ try receiver.value.readReply(timeout: .seconds(30)) }) else {
            Issue.record("no retry after reconnect"); return
        }
        #expect(second != lost)
        #expect(s.record.updates == pending)
        try replacement.send(.peerMessageReceived(agentID: s.lead, deliveryID: second))
        try await eventuallyOnMain("tracked input accepted") { s.record.updates.isEmpty }
        try await eventuallyOnMain("receipt in transcript") {
            s.h.server.queue.sync { s.h.server.rpcThread(forAgent: s.lead)?.operationsByEntry.values.contains(operation) == true }
        }
        // Crash window: transcript survived but state.json still contains the offered batch.
        let lead = s.lead
        try await s.updateHost {
            try await s.h.server.commitStateOffQueue { state in
                if let i = state.agents.firstIndex(where: { $0.id == lead }) { state.agents[i].orchestrator?.updates = pending }
            }
        }
        try await eventuallyOnMain("replay reconciled") { s.record.updates.isEmpty }
        #expect((try? await blocking({ try receiver.value.readReply(timeout: .milliseconds(300)) })) == nil)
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
        let retirement = OrchestratorRetirement(owner: owner, work: settled, agent: pi.agent)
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
        await #expect(throws: OrchestratorRefusal.self) { try await server.deleteAgent(reader, retirement: retirement) }
        #expect(server.state.agents.contains { $0.id == reader })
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
        let target = try #require(s.thread(1)?.id)
        let pinned = try git(["rev-parse", "HEAD"], in: s.repo).trimmingCharacters(in: .whitespacesAndNewlines)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/shop", number: 1)
        s.desk.pullRequestSeen(target, ThreadPullRequest(ref: ref, state: .open, headRefOid: pinned))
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
            try await s.finishes(2)
            try await eventuallyOnMain("reply settled before send returned") {
                s.record[2]?.reviewSending == nil && s.record[2]?.state == .done
            }
        }
        defer { deskBeforeRestart.reviewDelivered = nil }
        _ = try await s.desk.perform(.send(work: 2, text: "Verify again stall-review-pass"), from: owner)
        deskBeforeRestart.reviewDelivered = nil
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
        s.desk.pullRequestSeen(target, ThreadPullRequest(ref: ref, state: .open, headRefOid: "next"))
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

    @Test func anOrdinaryThreadCannotDispatch() async throws {
        let s = try await Setup()
        defer { s.stop() }
        await #expect(throws: OrchestratorRefusal.self) { try await s.desk.perform(.dispatch(work: [.init(title: "x", brief: "y")]), from: AgentID()) }
    }
}
