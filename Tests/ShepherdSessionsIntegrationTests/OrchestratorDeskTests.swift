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
        try await eventuallyOnMain("why it was kept") { s.record[1]?.detail.contains("uncommitted") == true }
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
        let seen = ThreadPullRequest(ref: ref, state: .open, headRefOid: oid)
        let first = try #require(s.thread(1))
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
        let seen = ThreadPullRequest(ref: ref, state: .open, headRefOid: h1)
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
        s.desk.pullRequestSeen(first.id, ThreadPullRequest(ref: ref, state: .open, headRefOid: h2))
        try await eventuallyOnMain("recovery to release", timeout: .seconds(30)) { s.thread(2) != nil }
        #expect(s.record[1]?.verifiedCommit == h2)
        await s.desk.tick()
        await s.desk.tick()
        #expect(secondCreates.withValue { $0 } == 1, "the follower starts exactly once")
        #expect(s.record[1]?.verifiedCommit == h2, "ticks keep the recovered head")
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
        let now = Date()
        var lead = OrchestratorLead()
        let id = try lead.add(.init(title: "Work", brief: "Do it", spaceID: space.id), at: now)
        var worker = Fixture.agent(in: space, name: "worker", status: .done)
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
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(ref: ref, state: .open, headRefOid: first))
        try await eventuallyOnMain("the head to verify", timeout: .seconds(30)) {
            s.record[1]?.verifiedCommit == first
        }
        try "second\n".write(to: checkout.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "second.txt"], in: checkout)
        _ = try git(["commit", "-qm", "second"], in: checkout)
        let second = try git(["rev-parse", "HEAD"], in: checkout).trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(second != first)
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(ref: ref, state: .open, headRefOid: second))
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
        s.desk.pullRequestSeen(worker.id, ThreadPullRequest(ref: ref, state: .open, headRefOid: first))
        try await eventuallyOnMain("the head to verify", timeout: .seconds(30)) {
            s.record[1]?.verifiedCommit == first
        }
        try "second\n".write(to: checkout.appendingPathComponent("second.txt"), atomically: true, encoding: .utf8)
        _ = try git(["add", "second.txt"], in: checkout)
        _ = try git(["commit", "-qm", "second"], in: checkout)
        let second = try git(["rev-parse", "HEAD"], in: checkout).trimmingCharacters(in: .whitespacesAndNewlines)
        let seen = ThreadPullRequest(ref: ref, state: .open, headRefOid: second)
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
}
