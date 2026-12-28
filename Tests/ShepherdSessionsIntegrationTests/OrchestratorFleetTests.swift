import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdTestSupport
import ShepherdTestKit
@testable import ShepherdSessions

@Suite("Orchestrator Fleet", .mainActorExclusive)
@MainActor
struct OrchestratorFleetTests {
    typealias Fleet = FleetDispatchTests
    static let model = "stub/model-a"

    func lead(on mac: Fleet.Mac) async throws -> (Fleet.Parent, OrchestratorDesk) {
        let parent = try await mac.parent()
        try parent.hello()
        try await mac.server.setOrchestrator(parent.agent.id, true)
        mac.server.serveOrchestrators(ThreadHosting(defaults: {
            ThreadHosting.Defaults(model: "stub/model-a", thinking: .off, serviceTier: .standard,
                                   worktreeBaseMode: .head, worktreeFetchBeforeCreate: false)
        }, launch: { AgentLaunchSettings() }, shell: { SessionCommand(argv: ["/bin/sh"], env: [:]) }))
        return (parent, try #require(mac.server.orchestratorDesk))
    }

    @Test func automaticWorkerCarriesUnpushedCommitAndOnlyTheDeskWakesItsLead() async throws {
        let (a, b, origin) = try await Fleet.pair(busyA: 90, busyB: 10, isolatedPi: true, loopbackOnly: true,
                                                 modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        // Only the identity uses a URL. Fetches go to the scratch bare repository.
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        try git(["switch", "-c", "unpushed"], in: a.folder)
        try git(["commit", "--allow-empty", "-m", "Only on A"], in: a.folder)
        let sha = try Fleet.head(a.folder)
        #expect(sha != origin.sha)
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        func work() -> OrchestratorWork? { a.server.state.agents.first { $0.id == id }?.orchestrator?[1] }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "stall", kind: .research)]), from: id)
        try await Fleet.wait("Fleet admission") { !a.sent().isEmpty || work()?.state == .failed || work()?.threadID != nil }
        let receipt = try #require(work()?.placement?.remote, "\(String(describing: work()))")
        #expect(receipt.commit == sha)
        let target = try await b.hostID()
        #expect(receipt.hostID == target)
        try await Fleet.wait("W1 running or refused", timeout: .seconds(45)) { a.sent().first?.state != .preparing }
        let record = try #require(a.sent().first)
        try #require(record.state == .running, "\(record)")
        let thread = try await b.runningThread(dispatch: receipt.dispatchID)
        let path = try #require(thread.worktreePath)
        try await Fleet.wait("checkout at exact SHA") { (try? Fleet.head(URL(fileURLWithPath: path))) == sha }
        try b.report(thread.id, .working)
        try await Fleet.wait("started") { b.server.queue.sync { b.server.fleet?.dispatch.inbound[receipt.dispatchID]?.startedWorking } == true }
        try await Fleet.wait("confirmed worker receipt") { work()?.state == .working }
        let status = try await desk.perform(.status(work: 1), from: id)
        #expect(status.contains("W1") && status.contains("Mac mini") && status.contains("running"))
        #expect(work()?.threadID == nil && work()?.placement?.remote?.agentID == thread.id)
        try b.report(thread.id, .done)
        let message = try #require(await parent.nextMessage())
        #expect(message.text.contains("W1") && message.text.contains("finished a turn"))
        try await Fleet.wait("acknowledgement") { work()?.state == .done && a.sent().first?.state == .done }
        await desk.workerChanged(id, receipt.dispatchID)
        let repeated = await parent.nextMessage(timeout: .milliseconds(200))
        #expect(repeated == nil)
        #expect(b.dispatched.count == 1 && a.sent().count == 1)
    }

    @Test(arguments: [false, true])
    func reviewUsesPublishedHeadWhileDependencyUsesUnpushedBranch(review: Bool) async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model], orchestrators: true)
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let branch = "orchestrator/w1-agent/example"
        try git(["switch", "-c", branch], in: a.folder)
        try git(["commit", "--allow-empty", "-m", "Prerequisite"], in: a.folder)
        let unpublished = try Fleet.head(a.folder)
        let sha = review ? origin.sha : unpublished
        try git(["switch", "-"], in: a.folder)
        try git(["commit", "--allow-empty", "-m", "Unrelated default"], in: a.folder)
        let checkout = try Fleet.head(a.folder)
        #expect(checkout != sha && unpublished != origin.sha)
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id, space = a.space.id, worker = AgentID()
        let binding = try #require(OrchestratorRepository.verified(a.space))
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/web", number: 7)
        let otherRef = ForgeItemRef(kind: .pullRequest, repo: "acme/web", number: 8)
        var hosting = a.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookup = { _ in nil }
        var answer = unpublished
        var lookupState: PullRequestState = .open
        var lookupRef = ref
        var lookupBranch = branch
        var lookupFails = false
        var lookupCount = 0
        var holdLookup: CheckedContinuation<Void, Never>?
        var lookupStarted: CheckedContinuation<Void, Never>?
        var shouldHoldLookup = false
        var lookupEntered = false
        hosting.lookupURL = { _, _ in
            lookupCount += 1
            if shouldHoldLookup {
                shouldHoldLookup = false
                lookupEntered = true
                lookupStarted?.resume()
                lookupStarted = nil
                await withCheckedContinuation { holdLookup = $0 }
            }
            if lookupFails { throw PullRequestLookupFailure(status: 1, said: "offline") }
            return .init(ref: lookupRef, state: lookupState, headRefName: lookupBranch, headRefOid: answer)
        }
        _ = a.server.servePullRequestLinks(hosting)
        try await desk.change(id) { lead, now in
            let source = try lead.add(.init(title: "Source", brief: "Change", spaceID: space), at: now)
            _ = lead.claim(source, thread: worker, branch: branch, repository: binding, at: now)
            lead.turnEnded(worker, text: "Committed", pullRequest: .init(number: 7, url: ref.url, merged: false, head: origin.sha), at: now)
            lead.updates.removeAll()
        }
        if review {
            let before = desk.lead(id)
            await #expect(throws: OrchestratorRefusal.self) {
                try await desk.perform(.dispatch(work: [.init(title: "Sibling", brief: "stall"),
                    .init(title: "Stale", brief: "stall", reviews: 1, host: b.name)]), from: id)
            }
            #expect(desk.lead(id) == before && a.sent().isEmpty)
            answer = origin.sha
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Verify", brief: "stall", kind: .research,
            after: review ? nil : ["W1"], reviews: review ? 1 : nil, host: b.name)]), from: id)
        try await Fleet.wait("dependent placement") { !a.sent().isEmpty || desk.lead(id)?[2]?.state == .failed }
        let sent = try #require(a.sent().first, "\(String(describing: desk.lead(id)?[2]))")
        #expect(sent.commitSHA == sha)
        let thread = try await b.runningThread(dispatch: sent.id)
        let path = try #require(thread.worktreePath)
        #expect(try Fleet.head(URL(fileURLWithPath: path)) == sha)
        #expect(try Fleet.head(a.folder) == checkout)
        if review {
            let pinnedPR = OrchestratorPullRequest(number: 7, url: ref.url, merged: false, head: origin.sha)
            #expect(desk.lead(id)?[2]?.reviewingHead == origin.sha)
            #expect(desk.lead(id)?[2]?.reviewingPullRequest == pinnedPR)
            #expect(!FleetDispatchGit.hasCommit(unpublished, in: path, fetching: false))
            try b.report(thread.id, .working)
            try await Fleet.wait("live pinned reviewer") {
                let row = desk.lead(id)?[2]
                return row?.state == .working && row?.placement?.remote?.revision == b.taken().first?.workerRevision
                    && b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.running == true }
            }
            nonisolated(unsafe) let tool = try ExtensionClient(path: b.host.socketPath)
            defer { tool.closeConnection() }
            let ask = OrchestratorCall.consult(question: "review.target", details: nil, options: nil, pictures: nil)
            func expectNeedsPerson(_ reqID: Int, _ reason: String) async throws {
                try tool.send(.orchestrator(id: reqID, agent: thread.id, request: ask))
                guard case .error(reqID, "needs_person", _) = try await tool.reply() else {
                    Issue.record("\(reason) received guidance")
                    return
                }
            }
            let beforeFresh = lookupCount
            try tool.send(.orchestrator(id: 700, agent: thread.id, request: ask))
            guard case .orchestrator(700, let text) = try await tool.reply() else {
                Issue.record("Pinned reviewer did not receive assignment guidance")
                return
            }
            #expect(lookupCount == beforeFresh + 1, "review.target must perform a fresh PR lookup")
            #expect(text.contains("assigned review target is W1") && text.contains("without editing"))
            #expect(!text.contains(ref.url) && !text.contains(branch))
            // Fresh open status checks: closed, merged, moved head, lookup error, wrong PR/branch all fail closed
            // even while the cached board still records the original open PR and head.
            lookupState = .closed
            try await expectNeedsPerson(701, "Closed PR")
            lookupState = .merged
            try await expectNeedsPerson(702, "Merged PR")
            lookupState = .open
            answer = unpublished
            try await expectNeedsPerson(703, "Moved PR head on forge")
            answer = origin.sha
            lookupFails = true
            try await expectNeedsPerson(704, "Failed PR lookup")
            lookupFails = false
            lookupRef = otherRef
            try await expectNeedsPerson(705, "Redirected PR ref at same head")
            lookupRef = ref
            lookupBranch = "other-branch"
            try await expectNeedsPerson(706, "Changed PR branch at same head")
            lookupBranch = branch
            // Replacing the producer's PR identity with another PR at the exact same commit SHA fails closed before lookup.
            try await desk.change(id) { lead, now in
                lead.pullRequestSeen(worker, .init(number: 8, url: otherRef.url, merged: false, head: origin.sha), at: now)
            }
            let beforeReplaced = lookupCount
            try await expectNeedsPerson(707, "Replaced source PR identity at same commit")
            #expect(lookupCount == beforeReplaced)
            // Restore original PR, then mutate source PR identity while the fresh lookup is in flight.
            try await desk.change(id) { lead, now in
                lead.pullRequestSeen(worker, pinnedPR, at: now)
            }
            lookupEntered = false
            shouldHoldLookup = true
            try tool.send(.orchestrator(id: 708, agent: thread.id, request: ask))
            let inFlight = Task { try await tool.reply() }
            if !lookupEntered {
                await withCheckedContinuation { lookupStarted = $0 }
            }
            try await desk.change(id) { lead, now in
                lead.pullRequestSeen(worker, .init(number: 8, url: otherRef.url, merged: false, head: origin.sha), at: now)
            }
            holdLookup?.resume()
            holdLookup = nil
            guard case .error(708, "needs_person", _) = try await inFlight.value else {
                Issue.record("In-flight source PR swap received guidance")
                return
            }
            // Stale recorded head also fails closed.
            try await desk.change(id) { lead, now in
                lead.pullRequestSeen(worker, .init(number: 7, url: ref.url, merged: false, head: unpublished), at: now)
            }
            try await expectNeedsPerson(709, "Stale review")
        }
        let key = try #require(a.space.repoKey)
        for bad in ["missing", "bad..name", "HEAD", branch + "^"] {
            #expect(throws: OrchestratorRefusal.self) {
                try OrchestratorRevision(source: 1, branch: bad, repository: binding, review: nil).pin(in: a.folder.path, repoKey: key)
            }
        }
        #expect(throws: OrchestratorRefusal.self) {
            try OrchestratorRevision(source: 1, branch: branch, repository: nil, review: nil).pin(in: binding.path, repoKey: key)
        }
        try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/replacement.git"], in: a.folder)
        #expect(throws: OrchestratorRefusal.self) {
            try OrchestratorRevision(source: 1, branch: branch, repository: binding, review: nil)
                .pin(in: binding.path, repoKey: "github.com/acme/replacement")
        }
    }

    @Test func anotherPublishedBranchFailsWorkerInsteadOfStrandingTheLead() async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Produce", brief: "stall", host: b.name)]), from: owner)
        let thread = try await b.runningThread()
        let folder = URL(fileURLWithPath: try #require(thread.worktreePath))
        try await Fleet.wait("assigned checkout") { (try? Fleet.head(folder)) == origin.sha }
        let assigned = try #require(b.taken().first?.branch)
        try b.report(thread.id, .working)
        try await Fleet.wait("actual execution") { desk.lead(owner)?[1]?.state == .working }
        try git(["switch", "-c", "other-published"], in: folder)
        try git(["commit", "--allow-empty", "-m", "Wrong branch"], in: folder)
        // Never push via the configured identity URL; only to the scratch bare repo.
        try git(["push", origin.url.path, "refs/heads/other-published"], in: folder)
        let ordinary = FleetDispatchGit.branchFacts(worktree: folder.path, branch: assigned, start: origin.sha)
        #expect(ordinary.branch == "other-published" && ordinary.pushed)
        // The stall stub intentionally never settles. Drive the receiver's
        // settled-turn callback, not an extension .done that pi holds while running.
        await b.server.queue.run {
            b.server.fleet?.dispatch.agentStatusChanged(thread.id, .done)
        }
        try await Fleet.wait("explicit receiver refusal") { b.taken().first?.state == .failed }
        try await Fleet.wait("failure reaches lead") { a.sent().first?.state == .failed && desk.lead(owner)?[1]?.state == .failed }
        for record in [try #require(b.taken().first), try #require(a.sent().first)] {
            #expect(record.failure == FleetDispatchCode.turnFailed && record.failureDetail?.contains("assigned branch") == true)
            #expect(record.branch == assigned && record.resultBranchFacts == nil && record.resultText == nil)
        }
        #expect(desk.lead(owner)?[1]?.placement?.remote?.head == nil)
    }

    @Test(arguments: ["missing", "wrong-repo", "repointed"])
    func invalidSettledEdgeRejectsReviewAndSiblingsAtomically(_ problem: String) async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id, space = a.space.id
        let binding = try #require(OrchestratorRepository.verified(a.space))
        let reviewBranch = "orchestrator/review"
        let sourceBranch = "orchestrator/dependency"
        try git(["branch", reviewBranch], in: a.folder)
        if problem != "missing" { try git(["branch", sourceBranch], in: a.folder) }
        let original = OrchestratorRepository(key: problem == "wrong-repo" ? "github.com/acme/other" : binding.key,
            path: problem == "repointed" ? binding.path + "-old" : binding.path)
        let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/web", number: 7)
        var hosting = a.server.headlessPullRequestHosting(closeOnMerge: { false })
        hosting.lookup = { _ in nil }
        let sha = origin.sha
        hosting.lookupURL = { _, _ in .init(ref: ref, state: .open, headRefName: reviewBranch, headRefOid: sha) }
        _ = a.server.servePullRequestLinks(hosting)
        let sources = [(reviewBranch, binding, AgentID()), (sourceBranch, original, AgentID())]
        try await desk.change(owner) { lead, now in
            for (branch, repo, thread) in sources {
                let number = try lead.add(.init(title: branch, brief: "Change", spaceID: space), at: now)
                _ = lead.claim(number, thread: thread, branch: branch, repository: repo, at: now)
                lead.turnEnded(thread, text: "Committed", pullRequest: branch == reviewBranch
                    ? .init(number: 7, url: ref.url, merged: false, head: sha) : nil, at: now)
            }
            lead.updates.removeAll()
        }
        let before = desk.lead(owner)
        await #expect(throws: OrchestratorRefusal.self) {
            try await desk.perform(.dispatch(work: [
                .init(title: "Review", brief: "stall", reviews: 1, host: b.name),
                .init(title: "Pending", brief: "stall", kind: .research),
                .init(title: "Dependent", brief: "stall", after: ["Pending", "W2"], host: b.name)
            ]), from: owner)
        }
        #expect(desk.lead(owner) == before && desk.lead(owner)?[1]?.reviewRounds == 0)
        #expect(a.sent().isEmpty && b.taken().isEmpty)
    }

    @Test(arguments: ["after", "review", "moved", "old"])
    func remoteResultStaysOnItsOriginalMac(_ mode: String) async throws {
        let (a, b, origin) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model], orchestrators: mode == "review")
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Produce", brief: "tools:1 hold-settle", host: b.name)]), from: owner)
        let producer = try await b.runningThread()
        let folder = URL(fileURLWithPath: try #require(producer.worktreePath))
        try await Fleet.wait("source checkout") { (try? Fleet.head(folder)) == origin.sha }
        // Gate the worker turn while the source-side commit and edit land: the stub holds before
        // its end until the settle file appears, so nothing below races turn timing.
        try await Fleet.wait("worker turn running") {
            b.server.queue.sync { b.server.rpcThread(forAgent: producer.id)?.running == true }
        }
        try b.report(producer.id, .working)
        try await Fleet.wait("source working") { desk.lead(owner)?[1]?.state == .working }
        try git(["commit", "--allow-empty", "-m", "Only on B"], in: folder)
        let sha = try Fleet.head(folder)
        try "private edit".write(to: folder.appendingPathComponent("private.txt"), atomically: true, encoding: .utf8)
        // Release the held turn to a real end and report done only once it settles: a synthetic
        // report mid-turn would be held for pi instead of completing the receipt. The tool call
        // gate comes first, then the settle hold; each expires on its own, so a slow host only
        // shortens the hold, never hangs the turn.
        try Data().write(to: folder.appendingPathComponent("tool-1"))
        try Data().write(to: folder.appendingPathComponent("settle"))
        try await Fleet.wait("worker settled") {
            b.server.queue.sync { b.server.rpcThread(forAgent: producer.id)?.running == false }
        }
        try b.report(producer.id, .done)
        // On a stuck receipt, capture the worker and both ledger sides so a
        // synthetic .done held during Pi reads differently from a lost ack. Same wait, no relaxation.
        func receiptStuckDetail() -> String {
            let worker = b.server.queue.sync { () -> (running: Bool, held: Bool, busy: Bool) in
                let thread = b.server.rpcThread(forAgent: producer.id)
                return (thread?.running ?? false, thread?.doneHeld ?? false, thread?.piBusy ?? false)
            }
            let (running, held, busy) = (worker.running, worker.held, worker.busy)
            let taken = b.taken().first
            let sent = a.sent().first
            let head = desk.lead(owner)?[1]?.placement?.remote?.head ?? "nil"
            let verdict: String
            if running {
                verdict = "worker still running"
            } else if held {
                verdict = "synthetic .done held during Pi (piBusy=\(busy))"
            } else if taken?.state == .done && sent?.state != .done {
                verdict = "B ledger done but A unacked (lost ack?)"
            } else if taken?.state != .done {
                verdict = "B ledger never reached done"
            } else {
                verdict = "ledgers done but head mismatch"
            }
            return "\(verdict); running=\(running) doneHeld=\(held) piBusy=\(busy) head=\(head) want=\(sha) " +
                "taken=\(taken?.state.rawValue ?? "nil")/rev\(taken?.workerRevision.map(String.init) ?? "nil")\(taken?.failure.map { "/\($0)" } ?? "") " +
                "sent=\(sent?.state.rawValue ?? "nil")/rev\(sent?.workerRevision.map(String.init) ?? "nil")\(sent?.failure.map { "/\($0)" } ?? "")"
        }
        do {
            try await Fleet.wait("source receipt") {
                desk.lead(owner)?[1]?.placement?.remote?.head == sha && b.taken().first?.state == .done && a.sent().first?.state == .done
            }
        } catch {
            throw WireError("timed out waiting for source receipt (\(mode)): \(receiptStuckDetail())")
        }
        let remote = try #require(desk.lead(owner)?[1]?.placement?.remote)
        let dependency = try #require(FleetWorkerDependency(work: 1, remote: remote))
        let sender = try await a.hostID()
        try await b.server.queue.runThrowing {
            let engine = try #require(b.server.fleet?.dispatch)
            func accepts(_ receipt: FleetWorkerDependency, _ agent: AgentID) -> Bool {
                engine.acceptsDependency(receipt, sender: sender, owner: agent, key: remote.repoKey)
            }
            #expect(accepts(dependency, owner))
            #expect(!accepts(dependency, AgentID()))
            engine.load()
            let restored = try #require(engine.inbound[remote.dispatchID])
            #expect(accepts(dependency, owner))
            engine.inbound[remote.dispatchID]?.startedWorking = false
            #expect(!accepts(dependency, owner))
            engine.inbound[remote.dispatchID] = restored
            engine.inbound[remote.dispatchID]?.record.workerStarted = nil
            #expect(!accepts(dependency, owner))
            engine.inbound[remote.dispatchID] = restored
            engine.inbound[remote.dispatchID]?.record.resultBranchFacts = nil
            #expect(!accepts(dependency, owner))
            engine.inbound[remote.dispatchID] = restored
            let original = engine.inbound[remote.dispatchID]?.workerProjectPath
            engine.inbound[remote.dispatchID]?.workerProjectPath = "/changed"
            #expect(!accepts(dependency, owner))
            engine.inbound[remote.dispatchID]?.workerProjectPath = original
            var other = remote
            other.branch = "fleet/not-assigned"
            let replacement = try #require(FleetWorkerDependency(work: 1, remote: other))
            #expect(!accepts(replacement, owner))
            var stale = remote
            stale.revision = dependency.revision - 1
            let old = try #require(FleetWorkerDependency(work: 1, remote: stale))
            #expect(!accepts(old, owner))
            let members = engine.peers
            engine.peers = { [] }
            #expect(!accepts(dependency, owner))
            engine.peers = members
        }
        var remoteReviewState: PullRequestState = .open
        var remoteReviewHead = origin.sha
        var remoteReviewFails = false
        var remoteReviewLookups = 0
        if mode == "review" {
            var hosting = a.server.headlessPullRequestHosting(closeOnMerge: { false })
            hosting.lookup = { _ in nil }
            let ref = ForgeItemRef(kind: .pullRequest, repo: "acme/web", number: 8)
            hosting.lookupURL = { selector, _ in
                remoteReviewLookups += 1
                if remoteReviewFails { throw PullRequestLookupFailure(status: 1, said: "offline") }
                guard selector == dependency.branch || selector == ref.url else { return nil }
                return .init(ref: ref, state: remoteReviewState, headRefName: dependency.branch, headRefOid: remoteReviewHead)
            }
            _ = a.server.servePullRequestLinks(hosting)
            let before = desk.lead(owner)
            await #expect(throws: OrchestratorRefusal.self) {
                try await desk.perform(.dispatch(work: [.init(title: "Stale PR", brief: "stall", reviews: 1)]), from: owner)
            }
            #expect(desk.lead(owner) == before && a.sent().count == 1)
            remoteReviewHead = sha
        }
        if mode == "moved" { try git(["commit", "--allow-empty", "-m", "Moved"], in: folder) }
        if mode == "old" {
            a.server.queue.sync {
                a.server.fleet?.dispatch.capabilityOverride = { _ in [RemoteProtocol.fleetDispatchOrchestratorCapability] }
            }
            let before = desk.lead(owner)
            await #expect(throws: OrchestratorRefusal.self) {
                try await desk.perform(.dispatch(work: [.init(title: "Sibling", brief: "stall"),
                    .init(title: "Verify", brief: "stall", after: ["W1"])]), from: owner)
            }
            #expect(desk.lead(owner) == before && a.sent().count == 1 && b.dispatched.count == 1)
            #expect(!FleetDispatchGit.hasCommit(sha, in: a.folder.path, fetching: false))
            #expect(try Fleet.head(a.folder) == origin.sha)
            return
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Verify", brief: "stall", kind: .research,
            after: mode == "review" ? nil : ["W1"], reviews: mode == "review" ? 1 : nil)]), from: owner)
        try await Fleet.wait("dependent worker") {
            desk.lead(owner)?[2]?.state == .failed || b.taken().contains { $0.orchestratorWork == 2 && $0.state == .running }
        }
        if mode == "moved" {
            #expect(desk.lead(owner)?[2]?.state == .failed)
            #expect(b.dispatched.count == 1)
        } else {
            let child = try #require(a.sent().first { $0.orchestratorWork == 2 }, "\(String(describing: desk.lead(owner)?[2]))")
            if mode == "review" {
                #expect(desk.lead(owner)?[2]?.reviewingHead == sha)
                #expect(desk.lead(owner)?[2]?.remoteReview?.number == 8)
                #expect(desk.lead(owner)?[2]?.reviewingPullRequest?.number == 8)
            }
            #expect(child.workerDependency == dependency && child.commitSHA == sha && child.snapshotBytes == nil)
            let consumer = try await b.runningThread(dispatch: child.id)
            let checkout = URL(fileURLWithPath: try #require(consumer.worktreePath))
            try await Fleet.wait("unpushed result checkout") { (try? Fleet.head(checkout)) == sha }
            #expect(!FileManager.default.fileExists(atPath: checkout.appendingPathComponent("private.txt").path))
            #expect(checkout != folder)
            try await b.server.queue.runThrowing {
                let engine = try #require(b.server.fleet?.dispatch)
                // Reload the receiver ledger, then replay the exact create as on a lost response.
                engine.load()
                var replay = FleetDispatchCreate(dispatchID: child.id, task: child.task, title: child.title, repoKey: child.repoKey,
                    model: child.model, thinking: child.thinking, from: .init(hostID: sender, hostName: "Lead", agentID: owner, agentTitle: "Lead"))
                replay.orchestratorWork = 2
                replay.workerDependency = dependency
                let echoed = Locked<AgentID?>(nil)
                engine.receiveCreate(replay, from: sender) { result in
                    if case .success(let record) = result { echoed.withValue { $0 = record.remoteAgentID } }
                }
                #expect(echoed.current == consumer.id)
            }
            #expect(b.dispatched.count == 2)
            if mode == "review" {
                try b.report(consumer.id, .working)
                try await Fleet.wait("live remote reviewer") {
                    let row = desk.lead(owner)?[2]
                    return row?.state == .working
                        && row?.placement?.remote?.revision == b.taken().first(where: { $0.id == child.id })?.workerRevision
                        && b.server.queue.sync { b.server.rpcThread(forAgent: consumer.id)?.running == true }
                }
                nonisolated(unsafe) let tool = try ExtensionClient(path: b.host.socketPath)
                defer { tool.closeConnection() }
                let ask = OrchestratorCall.consult(question: "review.target", details: nil, options: nil, pictures: nil)
                let beforeLookups = remoteReviewLookups
                try tool.send(.orchestrator(id: 750, agent: consumer.id, request: ask))
                guard case .orchestrator(750, let text) = try await tool.reply() else {
                    Issue.record("Remote producer reviewer did not receive guidance")
                    return
                }
                #expect(remoteReviewLookups == beforeLookups + 1)
                #expect(text.contains("assigned review target is W1") && text.contains("without editing"))
                remoteReviewState = .closed
                try tool.send(.orchestrator(id: 751, agent: consumer.id, request: ask))
                guard case .error(751, "needs_person", _) = try await tool.reply() else {
                    Issue.record("Closed remote PR received guidance")
                    return
                }
                remoteReviewState = .open
                remoteReviewHead = origin.sha
                try tool.send(.orchestrator(id: 752, agent: consumer.id, request: ask))
                guard case .error(752, "needs_person", _) = try await tool.reply() else {
                    Issue.record("Moved remote PR head received guidance")
                    return
                }
                remoteReviewHead = sha
                remoteReviewFails = true
                try tool.send(.orchestrator(id: 753, agent: consumer.id, request: ask))
                guard case .error(753, "needs_person", _) = try await tool.reply() else {
                    Issue.record("Failed remote PR lookup received guidance")
                    return
                }
            }
        }
        #expect(desk.lead(owner)?[1]?.branch == nil)
        #expect(!FleetDispatchGit.hasCommit(sha, in: a.folder.path, fetching: false))
        #expect(try Fleet.head(a.folder) == origin.sha)
    }

    @Test(arguments: ["pin", "sender", "receiver", "launch"])
    func ledgerWriteFailuresNeverLaunch(_ boundary: String) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let mac = boundary == "sender" || boundary == "pin" ? a : b
        let failed = Locked(false)
        await mac.server.queue.run {
            mac.server.fleet?.dispatch.writeLedger = { data, url in
                let name = boundary == "pin" ? FleetDispatch.pinsFile : boundary == "sender" ? FleetDispatch.outboundFile : FleetDispatch.inboundFile
                if url.lastPathComponent == name, data.count > 2,
                   boundary != "launch" || String(decoding: data, as: UTF8.self).contains("\"branch\":") {
                    failed.withValue { $0 = true }
                    return false
                }
                return FleetStore.write(data, to: url)
            }
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Write fence", brief: "stall", host: b.name)]), from: parent.agent.id)
        try await Fleet.wait("injected \(boundary) failure") { failed.current }
        try await Fleet.wait("terminal refusal") { a.sent().first?.state == .failed }
        #expect(b.dispatched.isEmpty)
        if boundary != "launch" { #expect(b.taken().isEmpty) }
        await mac.server.queue.run { mac.server.fleet?.dispatch.writeLedger = FleetStore.write }
    }

    @Test func incompleteStoredDeliveryIsRetiredOnceWithoutPublishingItsText() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id, space = a.space.id
        let remote = OrchestratorRemote(dispatchID: UUID(), hostID: try await b.hostID(), name: b.name,
            repoKey: Fleet.repoKey, commit: try Fleet.head(a.folder))
        try await desk.change(owner) { lead, now in
            let number = try lead.add(.init(title: "Verify", brief: "Check", spaceID: space, host: remote.name), at: now)
            _ = lead.claimRemote(number, remote: remote, model: "stub/model-a", thinking: .off, at: now)
        }
        let sender = try await a.hostID()
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            var legacy = FleetDispatchRecord(id: remote.dispatchID, parentAgentID: owner, parentHostID: sender,
                parentHostName: a.name, targetHostID: remote.hostID, state: .delivering, title: "Verify", task: "Check",
                repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/unverified",
                resultText: "unverified success", createdAt: engine.now)
            legacy.orchestratorWork = 1
            engine.outbound[legacy.id] = try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(legacy))
        }
        await desk.workerChanged(owner, remote.dispatchID)
        let message = try #require(await parent.nextMessage())
        #expect(message.text.contains("failed") && !message.text.contains("unverified success"))
        #expect(desk.lead(owner)?[1]?.state == .failed && desk.lead(owner)?[1]?.placement?.remote?.branch == nil)
        let retired = try #require(a.sent().first)
        #expect(retired.state == .failed && retired.resultText == nil && retired.branch == nil)
        await desk.workerChanged(owner, remote.dispatchID)
        let duplicate = await parent.nextMessage(timeout: .milliseconds(200))
        #expect(duplicate == nil && b.dispatched.isEmpty)
    }

    @Test func workerRejectsGenericControlsAndForgedPushes() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let owner = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Scoped", brief: "stall", host: b.name)]), from: owner)
        try await Fleet.wait("running worker") { a.sent().first?.state == .running }
        let worker = try #require(a.sent().first)
        let target = try #require(worker.targetHostID)
        try await a.server.queue.runThrowing {
            let engine = try #require(a.server.fleet?.dispatch)
            let commands: [FleetDispatchControl] = [.message(text: "again", delivery: .followUp), .cancel, .close, .rename(name: "Other"), .commit]
            for command in commands {
                let denied = Locked(false)
                engine.agentControl(from: owner, key: worker.id.uuidString, command) { result in
                    if case .failure(let problem) = result, problem == FleetDispatch.workerOwnershipRefusal { denied.withValue { $0 = true } }
                }
                #expect(denied.current)
            }
            engine.cancel(worker.id)
            let before = try #require(engine.record(worker.id))
            #expect(before.state == .running)
            #expect(!engine.result(worker.id, text: "no receipt", facts: nil, from: target))
            let mutations: [(inout FleetDispatchRecord) -> Void] = [
                { $0.targetHostID = UUID() }, { $0.parentHostID = UUID() }, { $0.parentAgentID = AgentID() },
                { $0.orchestratorWork = 99 }, { $0.repoKey = "wrong" }, { $0.commitSHA = "bad" },
                { $0.remoteAgentID = AgentID() }, { $0.workerRevision = 0 }, { $0.id = UUID() }
            ]
            for mutate in mutations {
                var forged = before
                forged.state = .delivering
                forged.resultText = "untrusted"
                forged.workerRevision = (before.workerRevision ?? 0) + 1
                mutate(&forged)
                #expect(!engine.changed(forged, from: target))
                #expect(engine.record(worker.id) == before)
            }
        }
        await #expect(throws: (any Error).self) { try await a.local.fleetAction(.cancelDispatch(id: worker.id)) }
        try await desk.stop(owner)
        try await Fleet.wait("coordinated cancellation") { b.taken().first?.state == .cancelled }
    }

    @Test func interruptedCleanBundleResumesByHashWithoutEdits() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        try git(["commit", "--allow-empty", "-m", "unpublished"], in: a.folder)
        let commit = try Fleet.head(a.folder)
        let (parent, desk) = try await lead(on: a)
        await a.server.queue.run { a.server.fleet?.dispatch.wire = { _ in throw RemoteHostClientError.disconnected } }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Resume", brief: "stall", host: b.name)]), from: parent.agent.id)
        try await Fleet.wait("lost transfer") { a.sent().first?.checkingDelivery == true }
        let sent = try #require(a.sent().first)
        let digest = try #require(sent.workerBundle)
        try "not part of the worker".write(to: a.folder.appendingPathComponent("dirty"), atomically: true, encoding: .utf8)
        await a.server.queue.run {
            guard let engine = a.server.fleet?.dispatch else { return }
            engine.wire = nil
            // Erase only process-local transfer state as a sender restart would.
            engine.releaseSnapshot(id: sent.id)
            engine.reconcile()
        }
        let thread = try await b.runningThread(dispatch: sent.id)
        let checkout = URL(fileURLWithPath: try #require(thread.worktreePath))
        try await Fleet.wait("same commit") { (try? Fleet.head(checkout)) == commit }
        #expect(a.sent().first?.workerBundle == digest)
        #expect(!FileManager.default.fileExists(atPath: checkout.appendingPathComponent("dirty").path))
        #expect(b.dispatched.count == 1)
    }

    @Test func remoteFactsRequireLiveAssignmentAndNegotiatedMemberLink() async throws {
        try StubPi.installAsEngine()
        let origin = try Fleet.makeOrigin()
        let a = try await Fleet.Mac("Lead Mac", origin: origin, isolatedPi: true, loopbackOnly: true, models: [Self.model], orchestrators: true)
        defer { a.stop() }
        let b = try await Fleet.Mac("Worker Mac", origin: origin, isolatedPi: true, loopbackOnly: true, models: [Self.model])
        defer { b.stop() }
        try await a.pair(with: b)
        try await Fleet.waitForReports(a, b)
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let leadID = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "stall", kind: .research, host: b.name)]), from: leadID)
        let thread = try await b.runningThread()
        try b.report(thread.id, .working)
        try await Fleet.wait("current live assignment") {
            let work = a.server.state.agents.first { $0.id == leadID }?.orchestrator?[1]
            return work?.state == .working && work?.placement?.remote?.revision == b.taken().first?.workerRevision
                && b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.running == true }
        }
        let record = try #require(b.taken().first)
        let sha = try #require(record.commitSHA)
        let tool = try ExtensionClient(path: b.host.socketPath)
        defer { tool.closeConnection() }
        func ask(_ key: String, details: String? = nil, expected: String) throws {
            try tool.send(.orchestrator(id: 800, agent: thread.id, request: .consult(question: key, details: details, options: nil, pictures: nil)))
            switch try tool.readReply() {
            case .orchestrator(800, let text):
                #expect(text.contains(leadID.rawValue) && text.contains(expected) && text.contains("NOT the person"))
            case .error(800, let code, let message):
                #expect(code == expected && !message.contains("synthetic"))
            default: Issue.record("Unexpected assignment reply")
            }
        }
        // This Mac has an app connected, but it did not negotiate an answer surface.
        try ask("report.format", expected: "consultation_unavailable")
        try ask("viewer.ready", expected: "consultation_unavailable")
        #expect(b.server.queue.sync { b.server.fleet?.dispatch.consultations.isEmpty == true })
        try ask("work.base", expected: sha)
        try ask("tests.scope", expected: "Research assignment")
        try ask("build.contention", expected: "desk: 0")
        try ask("review.target", expected: "needs_person")
        try ask("tests.scope", details: "accessToken=synthetic", expected: "consultation_unavailable")
        #expect(b.taken().first?.workerRevision == record.workerRevision)
        #expect(a.server.queue.sync { a.server.fleet?.dispatch.workerTickets.isEmpty == true })
        let member = try await a.connectAsPeer(b)
        defer { member.disconnect() }
        let query = WorkerRequest(lead: AgentID(), work: 1, dispatchID: record.id, worker: thread.id)
        let pin = try #require(FleetWorkerCall(query, record: record))
        let forged = FleetFactRequest(pin: pin, address: .init(work: 1, questionID: UUID(), attempt: UUID()), intent: .scope)
        #expect((try? await member.fleetFact(forged)) == nil)
        b.server.queue.sync { b.server.fleet?.dispatch.capabilityOverride = { _ in [RemoteProtocol.fleetWorkerCapability] } }
        try ask("tests.scope", expected: "needs_person")
        b.server.queue.sync { b.server.fleet?.dispatch.capabilityOverride = nil }
        let peer = try await b.hostID()
        _ = try await a.local.fleetAction(.remove(hostID: peer))
        try ask("tests.scope", expected: "needs_person")
    }

    @Test(arguments: ["accept", "revoke", "lostAck", "cancel"])
    func workerViewOnlyRoutesTheCurrentQuestionOfOwnedWork(_ mode: String) async throws {
        try StubPi.installAsEngine()
        let origin = try Fleet.makeOrigin()
        let a = try await Fleet.Mac("Lead Mac", origin: origin, isolatedPi: true, loopbackOnly: true, models: [Self.model], orchestrators: true, workerViewer: true)
        defer { a.stop() }
        let b = try await Fleet.Mac("Worker Mac", origin: origin, isolatedPi: true, loopbackOnly: true, models: [Self.model])
        defer { b.stop() }
        try await a.pair(with: b)
        try await Fleet.waitForReports(a, b)
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "stall", kind: .research, host: b.name)]), from: id)
        let thread = try await b.runningThread()
        let dispatch = try #require(thread.dispatchedFrom?.dispatchID)
        try b.report(thread.id, .working)
        try await Fleet.wait("live attempt and worker receipt") {
            b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.running == true }
                && a.server.state.agents.first { $0.id == id }?.orchestrator?[1]?.state == .working
        }
        let read = WorkerRequest(lead: id, work: 1, dispatchID: dispatch, worker: thread.id)
        let sent = Locked<[FleetWorkerCall]>([])
        a.server.queue.sync {
            a.server.fleet?.dispatch.workerTransport = { link, call in
                sent.withValue { $0.append(call) }
                let result = try await link.fleetWorker(call)
                if mode == "lostAck", case .answer = call.query.action { throw RemoteHostClientError.disconnected }
                return result
            }
        }
        func answer(_ address: WorkerConsultation.Address, _ option: Int = 0) -> WorkerRequest {
            .init(lead: id, work: 1, dispatchID: dispatch, worker: thread.id, action: .answer(address: address, option: option))
        }
        func refusedLocally(_ query: WorkerRequest, on client: RemoteHostClient) async {
            let count = sent.current.count
            let result = try? await client.workerView(query)
            #expect(result == nil)
            #expect(sent.current.count == count, "Not even an answer frame should leave the lead")
        }

        // Every adapter converges here. No method, title, ID or choice shape establishes authority.
        let dialogs = [
            #"{"type":"extension_ui_request","id":"codex","method":"select","title":"Codex: bash","message":"private-command","options":["Reject","Allow once"]}"#,
            #"{"type":"extension_ui_request","id":"claude","method":"confirm","title":"Grant access?"}"#,
            #"{"type":"extension_ui_request","id":"muse","method":"select","title":"Run command","message":"private-command","options":["Reject","Allow once"]}"#,
            #"{"type":"extension_ui_request","id":"input","method":"input","title":"Password","prefill":"secret"}"#,
            #"{"type":"extension_ui_request","id":"antigravity","method":"editor","title":"Token"}"#,
            #"{"type":"extension_ui_request","id":"pi","method":"select","title":"Layout?","options":["One","Two"]}"#
        ]
        for json in dialogs {
            let event = try JSONDecoder().decode(RPCEvent.self, from: Data(json.utf8))
            b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.handle(event) }
        }
        try await Fleet.wait("native prompts stay on the worker") { a.sent().first?.activity == "waiting on you" }
        let hidden = try await a.local.workerView(read)
        #expect(hidden.question == nil)
        let encoded = String(decoding: try JSONEncoder().encode(hidden), as: UTF8.self)
        #expect(!encoded.contains("Password") && !encoded.contains("secret") && !encoded.contains("private-command"))
        let fake = WorkerConsultation.Address(work: 1, questionID: UUID(), attempt: UUID())
        await refusedLocally(answer(fake), on: a.local)
        let member = try await b.connectAsPeer(a)
        defer { member.disconnect() }
        let nativeRecord = try #require(a.sent().first)
        let nativePin = try #require(FleetWorkerCall(answer(fake), record: nativeRecord))
        #expect((try? await member.fleetWorker(nativePin)) == nil)
        #expect(b.server.queue.sync { b.server.rpcThread(forAgent: thread.id)?.dialogs.count } == dialogs.count)
        b.server.queue.sync {
            guard let rpc = b.server.rpcThread(forAgent: thread.id) else { return }
            for dialog in rpc.dialogs { rpc.withdrawDialog(id: dialog.id) }
        }
        // Admission requires both ledgers and the desk projection. A push updates
        // the sender ledger before the main-actor desk can publish its revision.
        func readyForPreference() -> Bool {
            guard let record = a.sent().first, record.activity == "working",
                  let revision = record.workerRevision, b.taken().first?.workerRevision == revision else { return false }
            return desk.lead(id)?[1]?.placement?.remote?.revision == revision
        }
        try await Fleet.wait("native prompts cleared and projected") { readyForPreference() }
        // A tool going away retires its tickets. A later tool can ask the very same words.
        let first = try ExtensionClient(path: b.host.socketPath)
        try first.send(.orchestrator(id: 899, agent: thread.id, request: .consult(question: "report.format", details: nil,
                                                                                options: nil, pictures: nil)))
        try await Fleet.wait("first consultation") { a.sent().first?.activity == "consulting" }
        let superseded = try #require(try await a.local.workerView(read).question)
        first.closeConnection()
        try await Fleet.wait("caller disconnected and projected") { readyForPreference() }
        let tool = try ExtensionClient(path: b.host.socketPath)
        defer { tool.closeConnection() }
        try tool.send(.orchestrator(id: 900, agent: thread.id, request: .consult(question: "Layout?", details: "password=not-a-real-key",
                                                                                options: ["One", "Two"], pictures: nil)))
        guard case .error(900, "consultation_unavailable", _) = try tool.readReply() else {
            Issue.record("A secret-bearing request entered the broker")
            return
        }
        let secret = "clientSecret=synthetic"
        let refused: [OrchestratorCall] = [
            .consult(question: secret, details: nil, options: nil, pictures: nil),
            .consult(question: "report.format", details: "dbPassword: synthetic", options: nil, pictures: nil),
            .consult(question: "report.format", details: nil, options: ["accessToken=synthetic"], pictures: nil),
            .consult(question: "report.format", details: nil, options: nil, pictures: [secret]),
            .consult(question: "Grant access?", details: nil, options: ["Yes", "No"], pictures: nil)
        ]
        for (offset, call) in refused.enumerated() {
            let request = 910 + offset
            try tool.send(.orchestrator(id: request, agent: thread.id, request: call))
            guard case .error(let response, "consultation_unavailable", let message) = try tool.readReply() else {
                Issue.record("Non-catalog request entered the broker")
                return
            }
            #expect(response == request && !message.contains("synthetic"))
        }
        try tool.send(.orchestrator(id: 901, agent: thread.id, request: .consult(question: "report.format", details: nil,
                                                                                options: nil, pictures: nil)))
        try await Fleet.wait("typed consultation, no raw question on receipt") {
            a.server.state.agents.first { $0.id == id }?.orchestrator?[1]?.placement?.remote?.waitingForAnswer == true
        }
        try await Fleet.wait("new receipt on lead") { a.sent().first?.activity == "consulting" }
        await refusedLocally(answer(superseded.address), on: a.local)
        let view = try await a.local.workerView(read)
        let question = try #require(view.question)
        #expect(question.routine == .format)
        #expect(thread.dispatchedFrom?.agentID == id)
        let impersonation = WorkerRequest(lead: AgentID(), work: 1, dispatchID: dispatch, worker: thread.id)
        await refusedLocally(impersonation, on: a.local)
        #expect(view.assistantMessages == 1)
        #expect(a.sent().first?.activity == "consulting")
        let record = try #require(a.sent().first)
        let wrong = WorkerRequest(lead: id, work: 2, dispatchID: dispatch, worker: thread.id)
        await refusedLocally(wrong, on: a.local)
        let forgedLead = try #require(FleetWorkerCall(impersonation, record: record))
        #expect((try? await member.fleetWorker(forgedLead)) == nil)
        let wrongWork = try #require(FleetWorkerCall(wrong, record: record))
        #expect((try? await member.fleetWorker(wrongWork)) == nil)
        var forged = record
        forged.model = "wrong-model"
        let wrongPin = try #require(FleetWorkerCall(read, record: forged))
        #expect((try? await member.fleetWorker(wrongPin)) == nil)
        var stale = record
        stale.workerRevision = try #require(record.workerRevision) - 1
        let staleCall = try #require(FleetWorkerCall(read, record: stale))
        #expect((try? await member.fleetWorker(staleCall)) == nil)
        let other = try await a.connectAsPeer(b)
        defer { other.disconnect() }
        await refusedLocally(read, on: other)
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = { _ in [] } }
        await refusedLocally(answer(question.address), on: a.local)
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = nil }
        let second = RemoteHostClient(localSocket: a.host.dir.appendingPathComponent("h.sock").path)
        _ = try await second.connect(host: "", port: 0, token: a.token, clientName: "Other viewer", capabilities: RemoteProtocol.clientCapabilities + [RemoteProtocol.workerViewCapability])
        defer { second.disconnect() }
        await refusedLocally(answer(question.address), on: second)
        let secondCard = try #require(try await second.workerView(read).question)
        #expect(question.address != secondCard.address)
        second.disconnect()
        try await Fleet.wait("disconnect retires ticket") {
            a.server.queue.sync { a.server.fleet?.dispatch.workerTickets[secondCard.address.questionID] == nil }
        }
        await refusedLocally(answer(secondCard.address), on: a.local)
        await refusedLocally(answer(question.address, -1), on: a.local)
        await refusedLocally(answer(.init(work: 1, questionID: question.address.questionID, attempt: UUID())), on: a.local)
        let changedTarget = try #require(try await a.local.workerView(read).question)
        a.server.queue.sync { a.server.fleet?.dispatch.outbound[dispatch]?.targetHostID = UUID() }
        await refusedLocally(answer(changedTarget.address), on: a.local)
        a.server.queue.sync { a.server.fleet?.dispatch.outbound[dispatch] = record }
        await refusedLocally(answer(changedTarget.address), on: a.local)
        let expiring = try #require(try await a.local.workerView(read).question)
        a.clock.advance(61)
        await refusedLocally(answer(expiring.address), on: a.local)
        let current = try #require(try await a.local.workerView(read).question)
        let replacement = try #require(try await a.local.workerView(read).question)
        await refusedLocally(answer(current.address), on: a.local)
        let pinned = try #require(FleetWorkerCall(read, record: record))
        let direct = try #require(try await member.fleetWorker(pinned).question)
        #expect(direct.address != replacement.address)
        await refusedLocally(answer(direct.address), on: a.local)
        let directAnswer = try #require(FleetWorkerCall(answer(direct.address), record: record))
        do {
            _ = try await member.fleetDispatchControl(dispatch, .worker(directAnswer))
            Issue.record("Generic control sent a worker answer")
        } catch RemoteHostClientError.rejected(let code, _) { #expect(code == "unsupported") }
        #expect(b.server.queue.sync { b.server.fleet?.dispatch.consultations[dispatch] != nil })
        do {
            _ = try await a.local.orchestrators(.worker(answer(replacement.address)))
            Issue.record("Generic orchestrators sent a worker answer")
        } catch RemoteHostClientError.rejected(let code, _) { #expect(code == "unsupported") }
        #expect(sent.current.allSatisfy { $0.query.action == .inspect })
        if mode == "cancel" {
            try tool.send(.cancelAgentRequest(id: 901, agentID: thread.id))
            try await Fleet.wait("cancel retires pending advice") {
                b.server.queue.sync { b.server.fleet?.dispatch.consultations[dispatch] == nil }
            }
            #expect((try? await member.fleetWorker(directAnswer)) == nil)
            try await Fleet.wait("cancel reaches lead") { a.sent().first?.activity != "consulting" }
            await refusedLocally(answer(replacement.address), on: a.local)
            return
        }
        if mode == "revoke" {
            let target = try await b.hostID()
            _ = try await a.local.fleetAction(.remove(hostID: target))
            await refusedLocally(read, on: a.local)
            await refusedLocally(answer(replacement.address), on: a.local)
            return
        }
        do {
            let result = try await a.local.workerView(answer(replacement.address))
            #expect(mode == "accept" && result.accepted)
        } catch RemoteHostClientError.outcomeUnknown {
            #expect(mode == "lostAck")
        }
        guard case .orchestrator(901, let text) = try tool.readReply() else { Issue.record("No typed tool response"); return }
        #expect(text.contains("option 1") && text.contains("Not permission"))
        #expect(text.contains(id.rawValue) && text.contains("Bullets"))
        await refusedLocally(answer(replacement.address), on: a.local)
        #expect((try? await member.fleetWorker(directAnswer)) == nil)
        #expect(sent.current.filter { if case .answer = $0.query.action { return true }; return false }.count == 1)
    }

    @Test func namedWorkerChecksDestinationAndDoesNotFallBack() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: a.folder)
        // B still advertises the key but its checkout doesn't have that identity.
        let (parent, desk) = try await lead(on: a)
        _ = try await desk.perform(.dispatch(work: [.init(title: "Read", brief: "stall", host: b.name)]), from: parent.agent.id)
        let message = try #require(await parent.nextMessage())
        #expect(message.text.contains("W1") && message.text.contains("failed"))
        #expect(a.sent().first?.targetHostName == b.name)
        #expect(b.dispatched.isEmpty && a.server.state.agents.count == 1)
    }

    @Test(arguments: [false, true])
    func lostCreateAnswerChecksOnlyTheOriginalMacOrCancels(cancel: Bool) async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let parent = try await a.parent()
        try parent.hello()
        let info = try parent.info(try await parent.dispatch("stall", host: b.name))
        let id = try #require(UUID(uuidString: info.dispatchID))
        let original = try await b.runningThread(dispatch: id)
        let here = try await a.hostID(), there = try await b.hostID()
        try await Fleet.wait("sender to see one worker") { a.sent().first?.state == .running }

        // B really accepted it. Rewind only A's knowledge of that answer and drive the
        // actual create completion with a transport error and a queued Run here press.
        let checked = try await a.server.queue.runThrowing { () -> FleetDispatchRecord in
            let engine = try #require(a.server.fleet?.dispatch)
            var waiting = try #require(engine.record(id))
            waiting.state = .waitingRoom
            engine.roomWaits[id] = waiting
            engine.outbound[id]?.state = .preparing
            engine.outbound[id]?.remoteAgentID = nil
            let pressed = Locked(false)
            engine.roomPresses[id] = (here, { result in
                if case .failure = result { pressed.withValue { $0 = true } }
            })
            engine.created(id, .failure(RemoteHostClientError.disconnected), completion: nil)
            #expect(pressed.current && engine.roomWaits[id] == nil)
            let record = try #require(engine.record(id))
            let saved = try Data(contentsOf: engine.directory.appendingPathComponent(FleetDispatch.outboundFile))
            let restored = try JSONDecoder().decode([FleetDispatchRecord].self, from: saved)
            #expect(restored.first?.checkingDelivery == true && restored.first?.targetHostID == there)
            let refused = Locked(false)
            engine.retry(id, host: here) { result in
                if case .failure = result { refused.withValue { $0 = true } }
            }
            #expect(refused.current)
            engine.evaluate()
            if cancel { engine.cancel(id) }
            return record
        }
        #expect(checked.state == .preparing && checked.checkingDelivery == true)
        #expect(FleetDispatchInfo(checked).activity?.contains("Checking") == true)
        try await Fleet.wait("reconcile by ID or stop the receiver") {
            if cancel { return a.sent().first?.state == .cancelled && b.taken().first?.state == .cancelled }
            return a.sent().first?.state == .running && a.sent().first?.remoteAgentID == original.id
        }
        #expect(a.sent().first?.checkingDelivery == nil && a.sent().first?.targetHostID == there)
        #expect(a.dispatched.isEmpty && b.dispatched.map(\.id) == [original.id])
    }

    @Test func launchProviderUsesTheHarnessQualifiedModel() {
        #expect(FleetDispatch.launchProvider("kestrel:anthropic/claude") == "anthropic")
        #expect(FleetDispatch.launchProvider("openrouter/vendor/model:free") == "openrouter")
        #expect(FleetDispatch.launchProvider(nil) == nil)
    }

    @Test func stopFencesAReplayedNamedDispatch() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        for mac in [a, b] { try git(["remote", "set-url", "--push", "origin", "https://github.com/acme/web.git"], in: mac.folder) }
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        let call = OrchestratorCall.dispatch(work: [.init(title: "Stop", brief: "stall", host: b.name)], callID: "named-1")
        _ = try await desk.perform(call, from: id)
        _ = try await desk.perform(call, from: id)
        let thread = try await b.runningThread()
        let sent = try #require(a.sent().first)
        #expect(a.sent().count == 1 && sent.orchestratorWork == 1)
        try await desk.stop(id)
        try await Fleet.wait("receiver to honor Stop") { b.taken().first?.state == .cancelled }
        var create = FleetDispatchCreate(dispatchID: sent.id, task: sent.task, title: sent.title, repoKey: sent.repoKey,
            commitSHA: sent.commitSHA, model: sent.model, thinking: sent.thinking,
            from: .init(hostID: sent.parentHostID, hostName: sent.parentHostName, agentID: id, agentTitle: sent.parentTitle))
        create.orchestratorWork = 1
        let replay = create
        let answer = await b.server.queue.run { () -> FleetDispatchState? in
            var state: FleetDispatchState?
            b.server.fleet?.dispatch.receiveCreate(replay, from: sent.parentHostID) { state = try? $0.get().state }
            return state
        }
        #expect(answer == .cancelled)
        #expect(b.dispatched.map(\.id) == [thread.id])
        #expect(a.server.state.agents.first { $0.id == id }?.orchestrator?[1]?.state == .stopped)
    }

    @Test func oldAndStalePeersAreNotEligibleEvenByName() async throws {
        let (a, b, _) = try await Fleet.pair(isolatedPi: true, loopbackOnly: true, modelsA: [Self.model], modelsB: [Self.model])
        defer { a.stop(); b.stop() }
        let target = try await b.hostID()
        let record = FleetDispatchRecord(parentHostID: try await a.hostID(), parentHostName: a.name, title: "Check", task: "Read",
                                         repoKey: Fleet.repoKey, model: Self.model, createdAt: 0)
        func eligible() -> Bool {
            a.server.queue.sync { a.server.fleet?.dispatch.readyMacs(record).contains { $0.hostID == target } == true }
        }
        #expect(eligible())
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = { _ in [] } }
        #expect(!eligible())
        a.server.queue.sync { a.server.fleet?.dispatch.capabilityOverride = nil }
        a.clock.advance(FleetRoom.staleAfter + 1)
        #expect(!eligible())
    }

    @Test func sendingOffIsLocalAndRefusesExplicitRemoteAtomically() async throws {
        let (a, b, _) = try await Fleet.pair(sendWork: false, isolatedPi: true, loopbackOnly: true)
        defer { a.stop(); b.stop() }
        let (parent, desk) = try await lead(on: a)
        let id = parent.agent.id
        await #expect(throws: OrchestratorRefusal.self) {
            try await desk.perform(.dispatch(work: [.init(title: "Here", brief: "stall", host: "local"),
                                                     .init(title: "There", brief: "stall", host: b.name)]), from: id)
        }
        _ = try await desk.perform(.dispatch(work: [.init(title: "Automatic", brief: "stall")]), from: id)
        try await Fleet.wait("local W1") { a.server.state.agents.contains { $0.startedBy?.agentID == id } }
        let current = try #require(a.server.state.agents.first { $0.id == id }?.orchestrator)
        #expect(current.work.count == 1 && current[1]?.placement == .local)
        #expect(a.sent().isEmpty && b.taken().isEmpty)
    }
}
