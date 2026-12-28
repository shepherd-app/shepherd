import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// Which Orchestrator workers the pull request poll keeps asking GitHub about: active or in review
/// on a branch of their own, so a pull request opened outside their own turn is still found. Threads
/// on a base branch have none of their own and are never watched (#1409).
@Suite("Pull request watch")
struct PullRequestWatchTests {
    let now = Date(timeIntervalSince1970: 100)
    let space = SpaceID()
    let tab = TabID()

    /// A lead with one piece of work per state asked for, each on a thread of its own, and the agents
    /// for them. `branched` decides the work's recorded branch; `switched` a branch recorded on the
    /// thread instead, as an outside `git switch` leaves it.
    func state(work: [(OrchestratorWork.State, branched: Bool, switched: Bool)]) throws
        -> (ShepherdState, OrchestratorLead, [AgentID])
    {
        var lead = OrchestratorLead()
        var agents: [Agent] = []
        var threads: [AgentID] = []
        for (index, asked) in work.enumerated() {
            let id = index + 1
            let thread = AgentID()
            threads.append(thread)
            try lead.add(.init(title: "W\(id)", brief: "Make", spaceID: space), at: now)
            switch asked.0 {
            case .waiting:
                break
            case .working:
                _ = lead.claim(id, thread: thread, branch: asked.branched ? "orchestrator/w\(id)-x" : nil, at: now)
            case .inReview:
                _ = lead.claim(id, thread: thread, branch: asked.branched ? "orchestrator/w\(id)-x" : nil, at: now)
                _ = lead.started(id, thread: thread, model: nil)
                lead.turnEnded(thread, text: "Done", pullRequest: nil, at: now)
            case .needsYou:
                _ = lead.claim(id, thread: thread, branch: asked.branched ? "orchestrator/w\(id)-x" : nil, at: now)
                lead.needsPerson(thread, "Asked", tellLead: false, at: now)
            case .failed:
                _ = lead.claim(id, thread: thread, branch: asked.branched ? "orchestrator/w\(id)-x" : nil, at: now)
                lead.turnFailed(thread, "Broke", at: now)
            case .merged:
                _ = lead.claim(id, thread: thread, branch: asked.branched ? "orchestrator/w\(id)-x" : nil, at: now)
                _ = lead.started(id, thread: thread, model: nil)
                lead.turnEnded(thread, text: "Done", pullRequest: nil, at: now)
                _ = lead.pullRequestSeen(thread, .init(number: id, url: "https://github.com/acme/shop/pull/\(id)",
                                                       merged: true, head: "abc"), at: now)
            case .done, .stopped:
                _ = lead.claim(id, thread: thread, branch: asked.branched ? "orchestrator/w\(id)-x" : nil, at: now)
                try lead.settle(id, asked.0 == .done ? .done : .stopped, note: "", at: now)
            }
            agents.append(Agent(id: thread, name: "W\(id)", spaceID: space, tabID: tab,
                                worktreeBranch: asked.switched ? "feature/w\(id)" : nil))
        }
        var leadAgent = Agent(id: AgentID(), name: "Lead", spaceID: space, tabID: tab)
        leadAgent.orchestrator = lead
        agents.append(leadAgent)
        agents.append(Agent(id: AgentID(), name: "Ordinary", spaceID: space, tabID: tab))
        return (ShepherdState(agents: agents), lead, threads)
    }

    @Test func activeAndInReviewWorkersOnBranchesAreWatched() throws {
        let (state, _, threads) = try state(work: [(.working, true, false), (.inReview, true, false)])
        #expect(PullRequestLinks.watchedWorkers(in: state) == Set(threads))
    }

    @Test func aBranchRecordedOnlyOnTheThreadWatchesIt() throws {
        let (state, _, threads) = try state(work: [(.inReview, false, true)])
        #expect(PullRequestLinks.watchedWorkers(in: state) == Set(threads))
    }

    @Test func workersWithoutABranchAreNeverWatched() throws {
        let (state, _, _) = try state(work: [(.working, false, false), (.inReview, false, false)])
        #expect(PullRequestLinks.watchedWorkers(in: state).isEmpty)
    }

    @Test func settledWaitingAndHeldWorkIsNotWatched() throws {
        let states: [OrchestratorWork.State] = [.waiting, .needsYou, .failed, .merged, .done, .stopped]
        let (state, _, _) = try state(work: states.map { ($0, true, false) })
        #expect(PullRequestLinks.watchedWorkers(in: state).isEmpty)
    }

    @Test func leadsAndOrdinaryThreadsAreNotWatched() throws {
        let (state, _, _) = try state(work: [])
        #expect(PullRequestLinks.watchedWorkers(in: state).isEmpty)
    }
}
