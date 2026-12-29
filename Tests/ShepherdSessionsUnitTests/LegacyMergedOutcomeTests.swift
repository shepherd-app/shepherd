import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

struct LegacyMergedOutcomeTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    func legacyMerged() throws -> (OrchestratorLead, Int, FleetDispatchRecord) {
        var lead = OrchestratorLead()
        let space = SpaceID()
        let id = try lead.add(.init(title: "Ship", brief: "Run", spaceID: space), at: now)
        let placement = OrchestratorRemote(dispatchID: UUID(), hostID: UUID(), name: "Studio",
            repoKey: "github.com/team/web", commit: String(repeating: "a", count: 40))
        let claimedRemote = lead.claimRemote(id, remote: placement, model: "stub", thinking: .off, at: now)
        #expect(claimedRemote)
        var record = FleetDispatchRecord(id: placement.dispatchID, parentHostID: UUID(), parentHostName: "sender",
            targetHostID: placement.hostID, state: .delivering, title: "Ship", task: "Run", repoKey: placement.repoKey,
            commitSHA: placement.commit, branch: "fleet/ship", model: "stub", thinking: "off",
            remoteAgentID: AgentID(), resultText: "report", createdAt: 0)
        record.orchestratorWork = id
        record.workerRevision = 5
        record.workerStarted = true
        let head = String(repeating: "d", count: 40)
        record.resultBranchFacts = .init(branch: "fleet/ship", head: head)
        lead.observeRemote(id, dispatch: placement.dispatchID, record: record, at: now)
        let verified = try #require(lead[id])
        let merged = OrchestratorPullRequest(number: 8, url: "https://github.com/team/web/pull/8", merged: true, head: head)
        let applied = lead.observeRemotePull(verified, merged, at: now)
        #expect(applied)
        var legacy = try #require(lead[id]?.placement?.remote)
        legacy.verifiedLaunch = nil
        lead.work[0].placement = .fleet(legacy)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(lead[id]?.needsOutcomeValidation == true)
        return (lead, id, record)
    }

    @Test func revisionRefusesUnverifiedMergedPrerequisite() throws {
        var (lead, id, record) = try legacyMerged()
        let next = try lead.add(.init(title: "Next", brief: "Run", spaceID: SpaceID(), after: [id]), at: now)
        let item = try #require(lead[next])
        #expect(throws: OrchestratorRefusal.self) { try OrchestratorRevision.required(for: item, in: lead) }
        lead.validateOutcome(try #require(lead[id]), record: record, at: now)
        #expect(lead[id]?.needsOutcomeValidation == false)
        let revision = try OrchestratorRevision.required(for: try #require(lead[next]), in: lead)
        #expect(revision == nil)
    }

    @Test func statusQuarantinesLegacyMergedReport() throws {
        let (lead, id, _) = try legacyMerged()
        let item = try #require(lead[id])
        let line = OrchestratorText.line(item, in: lead, agents: [])
        #expect(line.contains("verifying") && !line.contains("PR #"))
        #expect(OrchestratorText.detail(item, in: lead, agents: [], lastMessage: nil) == line)
    }
}
