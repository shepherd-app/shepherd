import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

struct OrchestratorEvidenceStatusTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let shaA = String(repeating: "a", count: 40)
    let shepherdRepo = OrchestratorEvidenceDelivery.shepherdRepoKey

    private func makeSpace(repoKey: String?) -> Space {
        var space = Space(name: "Project", path: "/tmp/project")
        space.repoKey = repoKey
        return space
    }

    @Test func projectRepoKeyResolvesFromTrustedSourcesInPriorityOrder() throws {
        let space = makeSpace(repoKey: "github.com/acme/from-space")
        var lead = OrchestratorLead()
        let thread = AgentID()
        let id = try lead.add(.init(title: "Work", brief: "Do", spaceID: space.id), at: now)
        _ = lead.claim(id, thread: thread, branch: "feat/a",
                       repository: .init(key: "github.com/acme/from-repo", path: "/tmp/repo"), at: now)
        let item = try #require(lead[id])
        #expect(OrchestratorEvidenceStatus.projectRepoKey(for: item, spaces: [space]) == "github.com/acme/from-repo")

        // Falls back to Space.repoKey when work repository is absent
        let id2 = try lead.add(.init(title: "Work 2", brief: "Do", spaceID: space.id), at: now)
        let item2 = try #require(lead[id2])
        #expect(OrchestratorEvidenceStatus.projectRepoKey(for: item2, spaces: [space]) == "github.com/acme/from-space")

        // Falls back to PR URL when neither repository nor space has a key
        let bareSpace = makeSpace(repoKey: nil)
        let id3 = try lead.add(.init(title: "Work 3", brief: "Do", spaceID: bareSpace.id), at: now)
        let t3 = AgentID()
        _ = lead.claim(id3, thread: t3, branch: "feat/c", at: now)
        _ = lead.started(id3, thread: t3, model: nil)
        lead.turnEnded(t3, text: "PR", pullRequest: .init(
            number: 9, url: "https://github.com/shepherd-app/shepherd/pull/9",
            merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "nightly"), at: now)
        let item3 = try #require(lead[id3])
        #expect(OrchestratorEvidenceStatus.projectRepoKey(for: item3, spaces: [bareSpace]) == shepherdRepo)
    }

    @Test func hostDeliveryMapsTrustedUpdateStatusAndIsolatesUnrelatedProjects() throws {
        let shepherdSpace = makeSpace(repoKey: shepherdRepo)
        let unrelatedSpace = makeSpace(repoKey: "github.com/acme/web")
        var lead = OrchestratorLead()
        let t1 = AgentID()
        let w1 = try lead.add(.init(title: "Shepherd fix", brief: "Fix", spaceID: shepherdSpace.id), at: now)
        _ = lead.claim(w1, thread: t1, branch: "fix/a", at: now)
        _ = lead.started(w1, thread: t1, model: nil)
        lead.turnEnded(t1, text: "Merged", pullRequest: .init(
            number: 100, url: "https://github.com/shepherd-app/shepherd/pull/100",
            merged: true, head: shaA, checks: .passed, availability: .closed, baseRefName: "nightly"), at: now)

        let update = HostUpdateStatus(
            version: "0.0.0-nightly.20261231", build: "1643", channel: "nightly",
            phase: .available, offeredVersion: "0.0.0-nightly.20270101", canInstall: true
        )
        let item1 = try #require(lead[w1])
        let delivery = OrchestratorEvidenceStatus.delivery(
            for: item1, spaces: [shepherdSpace], hostUpdate: update, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.20261231", diskBuild: "1643"
        )
        let ev = OrchestratorWorkEvidence.evaluate(item1, in: lead, agents: [], delivery: delivery)
        #expect(ev.publication == .unknown)
        #expect(ev.availability == .available(channel: .nightly, version: "0.0.0-nightly.20270101", build: nil))
        // Without verified publication, installed stays unknown (never inferred from availability/merge!)
        #expect(ev.installed == .unknown(host: .init(channel: .nightly, version: "0.0.0-nightly.20261231", build: "1643")))

        // Unrelated project strips host update and installed info
        let w2 = try lead.add(.init(title: "Acme fix", brief: "Fix", spaceID: unrelatedSpace.id), at: now)
        let item2 = try #require(lead[w2])
        let unrelatedDelivery = OrchestratorEvidenceStatus.delivery(
            for: item2, spaces: [unrelatedSpace], hostUpdate: update, edition: .nightly,
            runningBuild: "1643", runningVersion: "0.0.0-nightly.20261231", diskBuild: "1643"
        )
        #expect(unrelatedDelivery.installed == nil)
        #expect(unrelatedDelivery.availability == nil)
    }

    @Test func devBinaryWithoutBuildOrChannelKeepsInstalledUnknown() throws {
        let shepherdSpace = makeSpace(repoKey: shepherdRepo)
        var lead = OrchestratorLead()
        let t1 = AgentID()
        let w1 = try lead.add(.init(title: "Shepherd fix", brief: "Fix", spaceID: shepherdSpace.id), at: now)
        _ = lead.claim(w1, thread: t1, branch: "fix/dev", at: now)
        _ = lead.started(w1, thread: t1, model: nil)
        lead.turnEnded(t1, text: "Merged", pullRequest: .init(
            number: 101, url: "https://github.com/shepherd-app/shepherd/pull/101",
            merged: true, head: shaA, checks: .passed, availability: .closed, baseRefName: "nightly"), at: now)

        let item = try #require(lead[w1])
        let delivery = OrchestratorEvidenceStatus.delivery(
            for: item, spaces: [shepherdSpace], hostUpdate: nil, edition: .main,
            runningBuild: nil, runningVersion: nil, diskBuild: nil
        )
        #expect(delivery.installed == nil)
        #expect(delivery.availability == nil)
        let ev = OrchestratorWorkEvidence.evaluate(item, in: lead, agents: [], delivery: delivery)
        #expect(ev.installed == .unknown(host: nil))
    }

    @Test func detailOutputExposesCompactEvidenceLine() throws {
        let shepherdSpace = makeSpace(repoKey: shepherdRepo)
        var lead = OrchestratorLead()
        let t1 = AgentID()
        let w1 = try lead.add(.init(title: "Evidence check", brief: "Do", spaceID: shepherdSpace.id), at: now)
        _ = lead.claim(w1, thread: t1, branch: "feat/ev",
                       repository: .init(key: shepherdRepo, path: "/tmp/shepherd"), at: now)
        _ = lead.started(w1, thread: t1, model: nil)
        lead.commitVerified(t1, commit: shaA)
        lead.turnEnded(t1, text: "Done", pullRequest: .init(
            number: 102, url: "https://github.com/shepherd-app/shepherd/pull/102",
            merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "nightly"), at: now)
        try lead.markReview(w1, head: shaA, action: .readyToMerge, evidence: "scripts/verify.py passed", proof: .github, at: now)

        let item = try #require(lead[w1])
        let detail = OrchestratorText.detail(item, in: lead, agents: [], lastMessage: nil)
        #expect(detail.contains("Evidence: tests verified (github @aaaaaaa) | review ready (@aaaaaaa, 0/2) | merge unmerged (PR #102) | publish not published | available not available (not merged) | installed not installed"))
    }
}
