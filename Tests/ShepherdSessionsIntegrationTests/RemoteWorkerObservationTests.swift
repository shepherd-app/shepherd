import Foundation
import Testing
import ShepherdCore
import ShepherdTestSupport
@testable import ShepherdSessions

@Suite("Lead-side remote PR observation", .mainActorExclusive)
@MainActor
struct RemoteWorkerObservationTests {
    actor GitHub {
        var calls = 0
        let head = String(repeating: "b", count: 40)
        func read(_ command: ForgeCommand) -> ForgeOutput {
            calls += 1
            #expect(command.arguments.prefix(3).elementsEqual(["gh", "api", "graphql"]))
            if calls == 2 { return ForgeOutput(status: 1) }
            let state = calls < 3 ? "OPEN" : calls == 3 ? "CLOSED" : "MERGED"
            let pull = """
            {"number":12,"createdAt":"2025-01-01T00:00:00Z","state":"\(state)","isDraft":false,
             "headRepository":{"nameWithOwner":"team/app"},"headRefName":"fleet/one","headRefOid":"\(head)",
             "commits":{"nodes":[{"commit":{"oid":"\(head)","statusCheckRollup":{"state":"PENDING",
             "contexts":{"totalCount":0,"nodes":[]}}}}]}}
            """
            let field = calls == 1 ? "\"pullRequests\":{\"nodes\":[\(pull)]}" : "\"pullRequest\":\(pull)"
            return .json("{\"data\":{\"repository\":{\"nameWithOwner\":\"team/app\",\(field)}}}")
        }
    }

    @Test func statusAndPollShareOneLeadPinAndNeverCloseTheWorker() async throws {
        let s = try await OrchestratorDeskTests.Setup()
        defer { s.stop() }
        let github = GitHub()
        var hosting = PullRequestLinkHosting(closeOnMerge: { true }, lookup: { _ in nil }, removeWorktreeAgent: { _ in
            Issue.record("remote PR observation attempted local cleanup")
            return nil
        })
        hosting.workerRead = { await github.read($0) }
        let links = s.h.server.servePullRequestLinks(hosting)
        let head = github.head
        let remote = OrchestratorRemote(dispatchID: UUID(), hostID: UUID(), name: "Studio", repoKey: "github.com/team/app",
                                        commit: String(repeating: "a", count: 40))
        let space = try #require(s.h.server.state.agents.first { $0.id == s.lead }?.spaceID)
        let worker = AgentID()
        let parentHost = UUID()
        try await s.desk.change(s.lead) { lead, now in
            let id = try lead.add(.init(title: "Fix", brief: "Run", spaceID: space, host: remote.name),
                                  at: Date(timeIntervalSince1970: 1_700_000_000))
            _ = lead.claimRemote(id, remote: remote, model: "stub", thinking: .off, at: now)
            var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: parentHost, parentHostName: "sender", targetHostID: remote.hostID,
                state: .done, title: "Fix", task: "Run", repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/one", model: "stub", thinking: "off",
                resultText: "I merged PR #999", createdAt: 0)
            record.orchestratorWork = id
            record.remoteAgentID = worker
            record.workerStarted = true
            record.workerRevision = 3
            record.resultBranchFacts = .init(branch: "fleet/one", head: head)
            lead.observeRemote(id, dispatch: remote.dispatchID, record: record, at: now)
            lead.updates.removeAll() // already delivered
        }
        let status = try await s.desk.perform(.status(work: 1), from: s.lead)
        #expect(status.contains("PR #12") && status.contains("checks: pending"))
        await links.poll()
        #expect(s.record[1]?.pullRequest?.checks == nil && s.record[1]?.state == .inReview)
        await links.poll()
        #expect(s.record[1]?.pullRequest?.availability == .closed && s.record[1]?.state == .inReview)
        await links.poll()
        await links.poll()
        #expect(s.record[1]?.state == .merged && s.record[1]?.placement?.remote?.dispatchID == remote.dispatchID)
        #expect(s.record.updates.isEmpty && links.links.isEmpty)
        #expect(await github.calls == 4)
    }
}
