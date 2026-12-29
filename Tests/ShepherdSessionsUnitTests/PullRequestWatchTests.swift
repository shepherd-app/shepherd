import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// Which Orchestrator workers the pull request poll keeps asking GitHub about: a change, active or
/// in review, on a branch of its own. What counts is the thread's own checkout — the recorded work
/// branch never qualifies one, since a move to the main checkout or a switch to base leaves it stale
/// while the thread's record tells the truth (#1409). A closed link a failure left stale is rechecked
/// until GitHub answers; a stopped lead's workers rest.
@Suite("Pull request watch")
struct PullRequestWatchTests {
    let now = Date(timeIntervalSince1970: 100)
    let space = SpaceID()
    let tab = TabID()

    struct Checkout {
        var path: String? = "/worktrees/shop/orchestrator-w1-x"
        var branch: String? = "orchestrator/w1-x"
        var read: String?
        var base: String? = "origin/main"
    }

    /// A lead with one piece of work per entry asked for, each on a thread of its own, and the agents
    /// for them. `itemBranch` is the work's recorded branch (stale after a move or a switch); the
    /// thread's `checkout` is what the host knows of where it actually sits.
    func state(work: [(kind: OrchestratorWork.Kind, state: OrchestratorWork.State, itemBranch: String?, checkout: Checkout)],
               stopped: Bool = false, recorded: [Int: OrchestratorPullRequest] = [:])
        throws -> (ShepherdState, OrchestratorLead, [AgentID])
    {
        var lead = OrchestratorLead()
        var agents: [Agent] = []
        var threads: [AgentID] = []
        for (index, asked) in work.enumerated() {
            let id = index + 1
            let thread = AgentID()
            threads.append(thread)
            try lead.add(.init(title: "W\(id)", brief: "Make", kind: asked.kind, spaceID: space), at: now)
            switch asked.state {
            case .waiting:
                break
            case .working:
                _ = lead.claim(id, thread: thread, branch: asked.itemBranch, at: now)
                _ = lead.started(id, thread: thread, model: nil)
            case .inReview:
                _ = lead.claim(id, thread: thread, branch: asked.itemBranch, at: now)
                _ = lead.started(id, thread: thread, model: nil)
                lead.turnEnded(thread, text: "Done", pullRequest: nil, at: now)
            case .needsYou:
                _ = lead.claim(id, thread: thread, branch: asked.itemBranch, at: now)
                lead.needsPerson(thread, "Asked", tellLead: false, at: now)
            case .failed:
                _ = lead.claim(id, thread: thread, branch: asked.itemBranch, at: now)
                lead.turnFailed(thread, "Broke", at: now)
            case .merged:
                _ = lead.claim(id, thread: thread, branch: asked.itemBranch, at: now)
                _ = lead.started(id, thread: thread, model: nil)
                lead.turnEnded(thread, text: "Done", pullRequest: nil, at: now)
                _ = lead.pullRequestSeen(thread, .init(number: id, url: "https://github.com/acme/shop/pull/\(id)",
                                                       merged: true, head: "abc"), at: now)
            case .done, .stopped:
                _ = lead.claim(id, thread: thread, branch: asked.itemBranch, at: now)
                try lead.settle(id, asked.state == .done ? .done : .stopped, note: "", at: now)
            }
            if let pull = recorded[id] { _ = lead.pullRequestSeen(thread, pull, at: now) }
            agents.append(Agent(id: thread, name: "W\(id)", spaceID: space, tabID: tab,
                                worktreeBranch: asked.checkout.branch, worktreeBase: asked.checkout.base,
                                worktreePath: asked.checkout.path,
                                checkout: asked.checkout.read.map { AgentCheckout(branch: $0, changedFiles: 0) }))
        }
        if stopped { lead.stopped = true }
        var leadAgent = Agent(id: AgentID(), name: "Lead", spaceID: space, tabID: tab)
        leadAgent.orchestrator = lead
        agents.append(leadAgent)
        agents.append(Agent(id: AgentID(), name: "Ordinary", spaceID: space, tabID: tab))
        return (ShepherdState(agents: agents), lead, threads)
    }

    func watched(_ state: ShepherdState, links: [AgentID: ThreadPullRequest] = [:], stale: Set<AgentID> = []) -> Set<AgentID> {
        PullRequestLinks.watchedWorkers(in: state, links: links, stale: stale)
    }

    @Test func activeAndInReviewChangesOnBranchesAreWatched() throws {
        let (state, _, threads) = try state(work: [
            (.change, .working, "orchestrator/w1-x", Checkout()),
            (.change, .inReview, "orchestrator/w2-x", Checkout()),
        ])
        #expect(watched(state) == Set(threads))
    }

    @Test func reviewsAndResearchAreNeverWatched() throws {
        let (state, _, _) = try state(work: [
            (.review, .working, "orchestrator/w1-x", Checkout()),
            (.research, .working, "orchestrator/w2-x", Checkout()),
            (.research, .inReview, "orchestrator/w3-x", Checkout()),
        ])
        #expect(watched(state).isEmpty)
    }

    @Test func aStaleRecordedBranchNeverQualifiesAMovedThread() throws {
        // Moved to the main checkout: the thread's own branch fields are gone, the work's stale.
        let (state, _, _) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout(path: nil, branch: nil, base: nil)),
        ])
        #expect(watched(state).isEmpty)
    }

    @Test func aSwitchToBaseIsNotWatchedButARenameIs() throws {
        let (state, _, threads) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout(branch: "main")),
            (.change, .inReview, "orchestrator/w2-x", Checkout(branch: "feature/refunds")),
        ])
        #expect(watched(state) == Set([threads[1]]))
    }

    @Test func theCheckoutReadRulesOverTheRecordedBranch() throws {
        let (state, _, threads) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout(branch: "feature/refunds", read: "main")),
            (.change, .inReview, "orchestrator/w2-x", Checkout(branch: "main", read: "feature/refunds")),
        ])
        #expect(watched(state) == Set([threads[1]]))
    }

    @Test func withNoBaseOnlyMainAndMasterReadAsBase() throws {
        let (state, _, threads) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout(branch: "main", base: nil)),
            (.change, .inReview, "orchestrator/w2-x", Checkout(branch: "develop", base: nil)),
        ])
        #expect(watched(state) == Set([threads[1]]))
    }

    @Test func aClosedPullRequestInReviewIsNotAskedAboutAgain() throws {
        let (state, _, threads) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout()),
            (.change, .working, "orchestrator/w2-x", Checkout()),
        ])
        let closed = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 7), state: .closed,
                                       headRefName: "orchestrator/w1-x")
        #expect(watched(state, links: [threads[0]: closed]) == Set([threads[1]]))
    }

    @Test func settledWaitingAndHeldWorkIsNotWatched() throws {
        let states: [OrchestratorWork.State] = [.waiting, .needsYou, .failed, .merged, .done, .stopped]
        let (state, _, _) = try state(work: states.map { (.change, $0, "orchestrator/w1-x", Checkout()) })
        #expect(watched(state).isEmpty)
    }

    @Test func leadsAndOrdinaryThreadsAreNotWatched() throws {
        let (state, _, _) = try state(work: [])
        #expect(watched(state).isEmpty)
    }

    @Test func aStaleClosureInReviewIsAskedAboutAgain() throws {
        let (state, _, threads) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout()),
            (.change, .inReview, "orchestrator/w2-x", Checkout()),
        ])
        let closed = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 7), state: .closed,
                                       headRefName: "orchestrator/w1-x")
        let links = [threads[0]: closed, threads[1]: closed]
        #expect(watched(state, links: links, stale: [threads[0]]) == Set([threads[0]]))
    }

    @Test func aStaleClosureStopsBeingWatchedOnceSettled() throws {
        let (state, _, threads) = try state(work: [
            (.change, .merged, "orchestrator/w1-x", Checkout()),
        ])
        let closed = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 7), state: .closed,
                                       headRefName: "orchestrator/w1-x")
        #expect(watched(state, links: [threads[0]: closed], stale: [threads[0]]).isEmpty)
    }

    @Test func anUnrelatedClosureDoesNotSilenceTheOwnedOpenPullRequest() throws {
        let (state, _, threads) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout()),
        ], recorded: [1: .init(number: 9, url: "https://github.com/acme/shop/pull/9", merged: false,
                                            head: "abc", availability: .open)])
        let closed = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 7), state: .closed,
                                       headRefName: "other")
        #expect(watched(state, links: [threads[0]: closed]) == Set(threads))
    }

    @Test func aClosureOfTheOwnedPullRequestItselfStillRests() throws {
        let (state, _, threads) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout()),
        ], recorded: [1: .init(number: 9, url: "https://github.com/acme/shop/pull/9", merged: false,
                                            head: "abc", availability: .closed)])
        let closed = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 9), state: .closed,
                                       headRefName: "orchestrator/w1-x")
        #expect(watched(state, links: [threads[0]: closed]).isEmpty)
    }

    @Test func aClosureOfTheOwnedOpenPullRequestItselfStillRests() throws {
        let (state, _, threads) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout()),
        ], recorded: [1: .init(number: 9, url: "https://github.com/acme/shop/pull/9", merged: false,
                                            head: "abc", availability: .open)])
        let closed = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 9), state: .closed,
                                       headRefName: "orchestrator/w1-x")
        #expect(watched(state, links: [threads[0]: closed]).isEmpty)
    }

    @Test func aClosedOwnedPullRequestWithAnUnrelatedClosureRests() throws {
        let (state, _, threads) = try state(work: [
            (.change, .inReview, "orchestrator/w1-x", Checkout()),
        ], recorded: [1: .init(number: 9, url: "https://github.com/acme/shop/pull/9", merged: false,
                                            head: "abc", availability: .closed)])
        let closed = ThreadPullRequest(ref: .init(kind: .pullRequest, repo: "acme/shop", number: 7), state: .closed,
                                       headRefName: "other")
        #expect(watched(state, links: [threads[0]: closed]).isEmpty)
    }

    @Test func aStoppedLeadIsNotWatched() throws {
        let (state, _, _) = try state(work: [
            (.change, .working, "orchestrator/w1-x", Checkout()),
            (.change, .inReview, "orchestrator/w2-x", Checkout()),
        ], stopped: true)
        #expect(watched(state).isEmpty)
    }
}
