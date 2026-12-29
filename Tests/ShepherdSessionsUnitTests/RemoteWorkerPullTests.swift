import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

struct RemoteWorkerPullTests {
    let sha = String(repeating: "b", count: 40)
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    func returned() throws -> OrchestratorLead {
        var lead = OrchestratorLead()
        let id = try lead.add(.init(title: "Ship", brief: "Run", spaceID: SpaceID(), host: "Studio"), at: now)
        let remote = OrchestratorRemote(dispatchID: UUID(), hostID: UUID(), name: "Studio", repoKey: "github.com/acme/web",
                                        commit: String(repeating: "a", count: 40))
        _ = lead.claimRemote(id, remote: remote, model: "stub", thinking: .off, at: now)
        let worker = AgentID()
        var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender", targetHostID: remote.hostID,
            state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/web", model: "stub", thinking: "off",
            resultText: "PR #9 merged, all checks passed", createdAt: 0)
        record.orchestratorWork = id
        record.remoteAgentID = worker
        record.workerStarted = true
        record.workerRevision = 3
        record.resultBranchFacts = .init(branch: "fleet/web", head: sha)
        lead.observeRemote(id, dispatch: remote.dispatchID, record: record, at: now)
        return lead
    }

    func fixture(_ state: String = "OPEN", pinned: Bool = false, number: Int = 8, repo: String = "Acme/Web",
                 source: String = "Acme/Web", branch: String = "fleet/web", head: String? = nil, commit: String? = nil,
                 date: String = "2025-03-20T00:00:00Z", checks: String = "SUCCESS") -> ForgeOutput {
        let pull = """
        {"number":\(number),"createdAt":"\(date)","state":"\(state)","isDraft":false,
         "headRefName":"\(branch)","headRefOid":"\(head ?? sha)","headRepository":{"nameWithOwner":"\(source)"},
         "commits":{"nodes":[{"commit":{"oid":"\(commit ?? sha)","statusCheckRollup":{"state":"\(checks)",
           "contexts":{"totalCount":1,"nodes":[{"__typename":"StatusContext","context":"build","state":"SUCCESS"}]}}}}]}}
        """
        let field = pinned ? "\"pullRequest\":\(pull)" : "\"pullRequests\":{\"nodes\":[\(pull)]}"
        return .json("{\"data\":{\"repository\":{\"nameWithOwner\":\"\(repo)\",\(field)}}}")
    }

    @Test(arguments: ["model", "thinking", "missingModel", "missingThinking"])
    func changedLaunchCannotUsePreviouslyVerifiedMerge(_ field: String) throws {
        var lead = try returned()
        let before = lead.work[0]
        let request = try #require(RemoteWorkerPull(before))
        let merged = try #require(request.read(fixture("MERGED")))
        switch field {
        case "model": lead.work[0].model = "other"
        case "thinking": lead.work[0].thinking = .high
        case "missingModel": lead.work[0].model = nil
        default: lead.work[0].thinking = nil
        }
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let changed = lead.work[0]
        #expect(changed.needsOutcomeValidation && RemoteWorkerPull(changed) == nil)
        lead.observeRemotePull(before, merged, at: now)
        lead.observeRemotePull(changed, merged, at: now)
        #expect(lead[1]?.state == .inReview && lead[1]?.pullRequest == nil)
    }

    @Test func exactHeadAndBothRepositoriesOnly() throws {
        var lead = try returned()
        let item = lead.work[0]
        #expect(item.pullRequest == nil && item.state == .inReview)
        #expect(throws: OrchestratorRefusal.self) { try lead.settle(1, .done, note: "merged", at: now) }
        let request = try #require(RemoteWorkerPull(item))
        #expect(request.command.arguments.contains("branch=fleet/web"))
        for output in [fixture("MERGED", repo: "other/web"), fixture("MERGED", source: "fork/web"),
                       fixture("MERGED", branch: "fleet/Web"), fixture("MERGED", head: String(repeating: "a", count: 40)),
                       fixture("MERGED", date: "2020-01-01T00:00:00Z"), fixture("UNKNOWN"), ForgeOutput(status: 1)] {
            #expect(request.read(output) == nil)
        }
        #expect(request.read(fixture(commit: "previous"))?.checks == nil)
        #expect(request.read(fixture(checks: "UNKNOWN"))?.checks == nil)
        #expect(request.read(fixture(checks: "FAILURE"))?.checks == .failed)
        #expect(request.read(fixture(checks: "PENDING"))?.checks == .pending)
    }

    @Test func legacyPRAndOfflineRecoveryDoNotSupplyProofOrRepeatNews() throws {
        let old = Data(#"{"number":8,"url":"https://github.com/acme/web/pull/8","merged":false}"#.utf8)
        let legacy = try JSONDecoder().decode(OrchestratorPullRequest.self, from: old)
        #expect(legacy.checks == nil && legacy.availability == nil && legacy.head == nil)
        var lead = try returned()
        let request = try #require(RemoteWorkerPull(lead.work[0]))
        let open = request.read(fixture())
        lead.observeRemotePull(lead.work[0], open, at: now)
        lead.updates.removeAll()
        let first = lead.unattended()
        #expect(first.count == 1)
        lead.observeRemotePull(lead.work[0], nil, at: now)
        lead.observeRemotePull(lead.work[0], open, at: now)
        lead.observeRemotePull(lead.work[0], open, at: now)
        let repeated = lead.unattended()
        #expect(lead.updates.isEmpty && repeated.isEmpty)
    }

    @Test func pinnedUntilConfirmedMergeEvenAcrossRestartAndOutage() throws {
        var lead = try returned()
        let original = lead.work[0]
        let updates = lead.updates
        let request = try #require(RemoteWorkerPull(original))
        lead.observeRemotePull(original, request.read(fixture()), at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let open = lead.work[0]
        #expect(open.pullRequest?.checks == .passed)
        let pinned = try #require(RemoteWorkerPull(open))
        #expect(!pinned.command.arguments.contains("branch=fleet/web"))
        #expect(pinned.read(fixture("MERGED", pinned: true, number: 9)) == nil)
        let changed = pinned.read(fixture("MERGED", pinned: true, head: "another"))
        #expect(changed == nil)
        lead.observeRemotePull(open, changed, at: now)
        #expect(lead[1]?.pullRequest?.checks == nil && lead[1]?.pullRequest?.number == 8)
        let merged = pinned.read(fixture("MERGED", pinned: true))
        lead.observeRemotePull(open, merged, at: now)
        #expect(lead[1]?.state == .inReview, "late lookup")
        lead.observeRemotePull(lead.work[0], pinned.read(fixture("CLOSED", pinned: true)), at: now)
        #expect(lead[1]?.state == .inReview && lead[1]?.pullRequest?.availability == .closed)
        let closed = lead.work[0]
        var stopped = lead
        try stopped.settle(1, .stopped, note: "abandon", at: now)
        stopped.observeRemotePull(closed, merged, at: now)
        #expect(stopped[1]?.state == .stopped)
        var advanced = lead
        var remote = try #require(closed.placement?.remote)
        remote.head = String(repeating: "c", count: 40)
        advanced.work[0].placement = .fleet(remote)
        advanced.observeRemotePull(closed, merged, at: now)
        #expect(advanced[1]?.state == .inReview)
        lead.observeRemotePull(closed, merged, at: now)
        #expect(lead[1]?.state == .merged && lead[1]?.placement == original.placement)
        #expect(lead.updates == updates)
        #expect(RemoteWorkerPull(lead.work[0]) == nil)
    }
}
