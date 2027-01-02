import Foundation
import Testing
@testable import ShepherdCore

struct OrchestratorEvidenceTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let space = SpaceID()
    let shaA = String(repeating: "a", count: 40)
    let shaB = String(repeating: "b", count: 40)
    let shaC = String(repeating: "c", count: 40)
    let shepherdRepo = OrchestratorEvidenceDelivery.shepherdRepoKey
    let otherRepo = "github.com/acme/web"

    private func makeChange(
        pr: OrchestratorPullRequest? = nil,
        verifiedCommit: String? = nil,
        merged: Bool = false,
        repoKey: String? = nil
    ) throws -> (OrchestratorLead, Int, AgentID) {
        var lead = OrchestratorLead()
        let thread = AgentID()
        let id = try lead.add(.init(title: "Fix issue", brief: "Do it", spaceID: space), at: now)
        let repo = repoKey.map { OrchestratorRepository(key: $0, path: "/tmp/repo") }
        _ = lead.claim(id, thread: thread, branch: "feat/fix", repository: repo, at: now)
        _ = lead.started(id, thread: thread, model: nil)
        if let verifiedCommit { lead.commitVerified(thread, commit: verifiedCommit) }
        lead.turnEnded(thread, text: "Opened PR", pullRequest: pr, at: now)
        if merged, var pr {
            pr.merged = true
            lead.pullRequestSeen(thread, pr, at: now)
        }
        return (lead, id, thread)
    }

    // MARK: - Test proof bound to SHA

    @Test func testProofVerifiedViaGitHubAndLocalAndBoth() throws {
        // GitHub passed
        let pr = OrchestratorPullRequest(number: 10, url: "https://github.com/shepherd-app/shepherd/pull/10",
                                         merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "nightly")
        var (lead, id, _) = try makeChange(pr: pr, verifiedCommit: shaA, repoKey: shepherdRepo)
        let ghEvidence = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(ghEvidence.testProof == .verified(head: shaA, source: .github, summary: nil))
        #expect(ghEvidence.compactLine.contains("tests verified (github @aaaaaaa)"))

        // Both GitHub passed + local proof on same SHA
        try lead.markReview(id, head: shaA, action: .readyToMerge, evidence: "scripts/verify.py passed", proof: .local, at: now)
        let bothEvidence = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(bothEvidence.testProof == .verified(head: shaA, source: .both, summary: "scripts/verify.py passed"))
        #expect(bothEvidence.compactLine.contains("tests verified (both @aaaaaaa)"))

        // Local proof when CI is skipped or absent
        let skippedPR = OrchestratorPullRequest(number: 11, url: "https://github.com/shepherd-app/shepherd/pull/11",
                                                merged: false, head: shaA, checks: .skipped, availability: .open, baseRefName: "nightly")
        var (lead2, id2, _) = try makeChange(pr: skippedPR, verifiedCommit: shaA, repoKey: shepherdRepo)
        let unproven = OrchestratorWorkEvidence.evaluate(try #require(lead2[id2]), in: lead2, agents: [])
        #expect(unproven.testProof == .unproven(head: shaA, checks: .skipped))
        #expect(unproven.compactLine.contains("tests unproven (skipped CI @aaaaaaa)"))

        try lead2.markReview(id2, head: shaA, action: .readyToMerge, evidence: "Unit tests green", proof: .local, at: now)
        let localOnly = OrchestratorWorkEvidence.evaluate(try #require(lead2[id2]), in: lead2, agents: [])
        #expect(localOnly.testProof == .verified(head: shaA, source: .local, summary: "Unit tests green"))
        #expect(localOnly.compactLine.contains("tests verified (local @aaaaaaa)"))
    }

    @Test func testProofFailedPendingAbsentAndUnknown() throws {
        // Failed checks
        let failedPR = OrchestratorPullRequest(number: 12, url: "https://github.com/shepherd-app/shepherd/pull/12",
                                               merged: false, head: shaA, checks: .failed, availability: .open)
        let (leadFail, idFail, _) = try makeChange(pr: failedPR, verifiedCommit: shaA)
        let evFail = OrchestratorWorkEvidence.evaluate(try #require(leadFail[idFail]), in: leadFail, agents: [])
        #expect(evFail.testProof == .failed(head: shaA, source: .github))
        #expect(evFail.compactLine.contains("tests failed (github @aaaaaaa)"))

        // Pending checks
        let pendingPR = OrchestratorPullRequest(number: 13, url: "https://github.com/shepherd-app/shepherd/pull/13",
                                                merged: false, head: shaA, checks: .pending, availability: .open)
        let (leadPend, idPend, _) = try makeChange(pr: pendingPR, verifiedCommit: shaA)
        let evPend = OrchestratorWorkEvidence.evaluate(try #require(leadPend[idPend]), in: leadPend, agents: [])
        #expect(evPend.testProof == .pending(head: shaA))

        // Absent checks (never inferred as passing)
        let absentPR = OrchestratorPullRequest(number: 14, url: "https://github.com/shepherd-app/shepherd/pull/14",
                                               merged: false, head: shaA, checks: .absent, availability: .open)
        let (leadAbs, idAbs, _) = try makeChange(pr: absentPR, verifiedCommit: shaA)
        let evAbs = OrchestratorWorkEvidence.evaluate(try #require(leadAbs[idAbs]), in: leadAbs, agents: [])
        #expect(evAbs.testProof == .unproven(head: shaA, checks: .absent))

        // Unknown checks (lookup unavailable)
        let unknownPR = OrchestratorPullRequest(number: 15, url: "https://github.com/shepherd-app/shepherd/pull/15",
                                                merged: false, head: shaA, checks: nil, availability: .open)
        let (leadUnk, idUnk, _) = try makeChange(pr: unknownPR, verifiedCommit: shaA)
        let evUnk = OrchestratorWorkEvidence.evaluate(try #require(leadUnk[idUnk]), in: leadUnk, agents: [])
        #expect(evUnk.testProof == .unknown)
    }

    @Test func testProofDetectsMovedHead() throws {
        // Local verified commit moved ahead of the PR head whose checks passed
        let pr = OrchestratorPullRequest(number: 16, url: "https://github.com/shepherd-app/shepherd/pull/16",
                                         merged: false, head: shaA, checks: .passed, availability: .open)
        let (lead, id, _) = try makeChange(pr: pr, verifiedCommit: shaB)
        let evidence = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(evidence.testProof == .movedHead(previousHead: shaA, currentHead: shaB))
        #expect(evidence.compactLine.contains("tests moved head (aaaaaaa -> bbbbbbb)"))
    }

    // MARK: - Review lifecycle states

    @Test func reviewStatesCoveringActiveChangesVerifyingReadyStaleAndCap() throws {
        let pr = OrchestratorPullRequest(number: 20, url: "https://github.com/shepherd-app/shepherd/pull/20",
                                         merged: false, head: shaA, checks: .passed, availability: .open)
        var (lead, id, thread) = try makeChange(pr: pr, verifiedCommit: shaA, repoKey: shepherdRepo)

        // None initially
        #expect(OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: []).review == .none(rounds: 0, limit: 2))

        // Active reviewer on current head
        let rev1 = try lead.add(.init(title: "Review 1", brief: "Check", kind: .review, spaceID: space, reviews: id), at: now)
        let rev1Thread = AgentID()
        _ = lead.claim(rev1, thread: rev1Thread, branch: "feat/fix", at: now)
        _ = lead.started(rev1, thread: rev1Thread, model: nil)
        let activeEv = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(activeEv.review == .reviewing(reviewer: rev1, head: shaA, rounds: 1, limit: 2))
        // Review work item itself shows current
        let revWorkEv = OrchestratorWorkEvidence.evaluate(try #require(lead[rev1]), in: lead, agents: [])
        #expect(revWorkEv.review == .reviewWorkCurrent(target: id, head: shaA))
        #expect(revWorkEv.testProof == .notApplicable)
        #expect(revWorkEv.merge == .notApplicable)

        // Finish reviewer 1, mark changesRequested
        lead.turnEnded(rev1Thread, text: "Needs changes", pullRequest: nil, at: now)
        try lead.markReview(id, head: shaA, action: .changesRequested, evidence: "Fix edge case", at: now)
        let crEv = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(crEv.review == .changesRequested(head: shaA, summary: "Fix edge case", rounds: 1, limit: 2))

        // Mark verifying with waitingOn
        let helper = try lead.add(.init(title: "Helper", brief: "Run", kind: .research, spaceID: space), at: now)
        try lead.markReview(id, head: shaA, action: .verifying, evidence: "Waiting on helper", waitingOn: helper, at: now)
        let verEv = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(verEv.review == .verifying(head: shaA, summary: "Waiting on helper", waitingOn: helper, rounds: 1, limit: 2))
        #expect(verEv.compactLine.contains("waits on W\(helper)"))

        // Mark readyToMerge
        try lead.markReview(id, head: shaA, action: .readyToMerge, evidence: "CI green", proof: .github, at: now)
        let readyEv = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(readyEv.review == .ready(head: shaA, proof: .github, summary: "CI green", rounds: 1, limit: 2))

        // Head moves to shaB -> prior review becomes stale
        let prB = OrchestratorPullRequest(number: 20, url: "https://github.com/shepherd-app/shepherd/pull/20",
                                          merged: false, head: shaB, checks: .passed, availability: .open)
        lead.commitVerified(thread, commit: shaB)
        lead.pullRequestSeen(thread, prB, at: now)
        let staleEv = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(staleEv.review == .stale(reviewedHead: shaA, currentHead: shaB, rounds: 1, limit: 2))
        // And reviewer 1's own work item reads stale
        let staleRevWork = OrchestratorWorkEvidence.evaluate(try #require(lead[rev1]), in: lead, agents: [])
        #expect(staleRevWork.review == .reviewWorkStale(target: id, reviewedHead: shaA, currentHead: shaB))

        // Second review hits the 2-review cap
        let rev2 = try lead.add(.init(title: "Review 2", brief: "Check", kind: .review, spaceID: space, reviews: id), at: now)
        let rev2Thread = AgentID()
        _ = lead.claim(rev2, thread: rev2Thread, branch: "feat/fix", at: now)
        _ = lead.started(rev2, thread: rev2Thread, model: nil)
        lead.turnEnded(rev2Thread, text: "Still gaps", pullRequest: nil, at: now)
        let capEv = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(capEv.review == .capReached(rounds: 2, limit: 2))
        #expect(capEv.compactLine.contains("review cap reached (2/2)"))
    }

    @Test func researchWorkIsNotApplicable() throws {
        var lead = OrchestratorLead()
        let id = try lead.add(.init(title: "Investigate", brief: "Read code", kind: .research, spaceID: space), at: now)
        let ev = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [])
        #expect(ev.testProof == .notApplicable)
        #expect(ev.review == .notApplicable)
        #expect(ev.merge == .notApplicable)
        #expect(ev.publication == .notApplicable(.nonChangeWork))
        #expect(ev.availability == .notApplicable(.nonChangeWork))
        #expect(ev.installed == .notApplicable(.nonChangeWork))
        #expect(ev.compactLine == "Evidence: n/a (research)")
    }

    // MARK: - Merge states

    @Test func mergeStatesConfirmedUnmergedDraftClosedAndUnknown() throws {
        // No PR
        let (leadNone, idNone, _) = try makeChange(pr: nil)
        #expect(OrchestratorWorkEvidence.evaluate(try #require(leadNone[idNone]), in: leadNone, agents: []).merge == .unmerged(prNumber: nil, draft: false))

        // Draft PR
        let draftPR = OrchestratorPullRequest(number: 30, url: "https://github.com/shepherd-app/shepherd/pull/30",
                                              merged: false, head: shaA, checks: .passed, availability: .draft)
        let (leadDraft, idDraft, _) = try makeChange(pr: draftPR)
        #expect(OrchestratorWorkEvidence.evaluate(try #require(leadDraft[idDraft]), in: leadDraft, agents: []).merge == .unmerged(prNumber: 30, draft: true))

        // Closed unmerged PR
        let closedPR = OrchestratorPullRequest(number: 31, url: "https://github.com/shepherd-app/shepherd/pull/31",
                                               merged: false, head: shaA, checks: .passed, availability: .closed)
        let (leadClosed, idClosed, _) = try makeChange(pr: closedPR)
        #expect(OrchestratorWorkEvidence.evaluate(try #require(leadClosed[idClosed]), in: leadClosed, agents: []).merge == .closedUnmerged(prNumber: 31))

        // Lookup unavailable (availability == nil) -> unknown
        let unkPR = OrchestratorPullRequest(number: 32, url: "https://github.com/shepherd-app/shepherd/pull/32",
                                            merged: false, head: shaA, checks: nil, availability: nil)
        let (leadUnk, idUnk, _) = try makeChange(pr: unkPR)
        #expect(OrchestratorWorkEvidence.evaluate(try #require(leadUnk[idUnk]), in: leadUnk, agents: []).merge == .unknown)

        // Confirmed merge
        let openPR = OrchestratorPullRequest(number: 33, url: "https://github.com/shepherd-app/shepherd/pull/33",
                                             merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "nightly")
        let (leadMerged, idMerged, _) = try makeChange(pr: openPR, verifiedCommit: shaA, merged: true, repoKey: shepherdRepo)
        #expect(OrchestratorWorkEvidence.evaluate(try #require(leadMerged[idMerged]), in: leadMerged, agents: []).merge
                == .confirmed(prNumber: 33, head: shaA, baseBranch: "nightly"))
    }

    // MARK: - Unrelated projects & non-release branches

    @Test func unrelatedProjectMarksDeliveryNotApplicable() throws {
        let pr = OrchestratorPullRequest(number: 40, url: "https://github.com/acme/web/pull/40",
                                         merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "main")
        let (lead, id, _) = try makeChange(pr: pr, verifiedCommit: shaA, merged: true, repoKey: otherRepo)
        // Even if host installed info is provided, it must never attach to an unrelated project.
        let delivery = OrchestratorEvidenceDelivery(
            projectRepoKey: otherRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly", build: "1650", tag: "nightly-1", draft: false)),
            availability: .init(channel: .nightly, state: .available(version: "0.0.0-nightly", build: "1650")),
            installed: .init(channel: .nightly, version: "0.0.0-nightly", build: "1650")
        )
        let ev = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: delivery)
        #expect(ev.merge == .confirmed(prNumber: 40, head: shaA, baseBranch: "main"))
        #expect(ev.publication == .notApplicable(.unrelatedProject))
        #expect(ev.availability == .notApplicable(.unrelatedProject))
        #expect(ev.installed == .notApplicable(.unrelatedProject))
        #expect(ev.compactLine.contains("publish n/a (unrelated project)"))
    }

    @Test func nonReleaseBranchMarksDeliveryNotApplicable() throws {
        let pr = OrchestratorPullRequest(number: 41, url: "https://github.com/shepherd-app/shepherd/pull/41",
                                         merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "feat/parent")
        let (lead, id, _) = try makeChange(pr: pr, verifiedCommit: shaA, merged: true, repoKey: shepherdRepo)
        let delivery = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            installed: .init(channel: .nightly, version: "0.0.0-nightly", build: "1650")
        )
        let ev = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: delivery)
        #expect(ev.publication == .notApplicable(.nonReleaseBranch("feat/parent")))
        #expect(ev.availability == .notApplicable(.nonReleaseBranch("feat/parent")))
        #expect(ev.installed == .notApplicable(.nonReleaseBranch("feat/parent")))
    }

    // MARK: - Publication, availability, installed (never infer installed from published!)

    @Test func neverInfersInstalledFromPublished() throws {
        let pr = OrchestratorPullRequest(number: 50, url: "https://github.com/shepherd-app/shepherd/pull/50",
                                         merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "nightly")
        let (lead, id, _) = try makeChange(pr: pr, verifiedCommit: shaA, merged: true, repoKey: shepherdRepo)

        // Published #1650, available #1650, but host is still on #1643 -> NOT installed!
        let notYet = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly.20270101", build: "1650", tag: "nightly-20270101", draft: false)),
            availability: .init(channel: .nightly, state: .available(version: "0.0.0-nightly.20270101", build: "1650")),
            installed: .init(channel: .nightly, version: "0.0.0-nightly.20261231", build: "1643")
        )
        let evNotYet = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: notYet)
        #expect(evNotYet.publication == .published(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650", tag: "nightly-20270101"))
        #expect(evNotYet.availability == .available(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650"))
        #expect(evNotYet.installed == .notInstalled(
            host: .init(channel: .nightly, version: "0.0.0-nightly.20261231", build: "1643"),
            expectedVersion: "0.0.0-nightly.20270101", expectedBuild: "1650"
        ))
        #expect(evNotYet.compactLine.contains("installed not installed (host nightly 0.0.0-nightly.20261231 #1643, need #1650)"))

        // Published #1650, no installed observation -> unknown (never inferred!)
        let noHost = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly.20270101", build: "1650", tag: "nightly-20270101", draft: false)),
            availability: .init(channel: .nightly, state: .available(version: "0.0.0-nightly.20270101", build: "1650")),
            installed: nil
        )
        let evNoHost = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: noHost)
        #expect(evNoHost.installed == .unknown(host: nil))

        // Published #1650, host verified at exact matching release #1650 -> verified!
        let verified = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly.20270101", build: "1650", tag: "nightly-20270101", draft: false)),
            availability: .init(channel: .nightly, state: .upToDate(version: "0.0.0-nightly.20270101", build: "1650")),
            installed: .init(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650")
        )
        let evVerified = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: verified)
        #expect(evVerified.availability == .available(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650"))
        #expect(evVerified.installed == .verified(host: .init(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650")))
        #expect(evVerified.compactLine.contains("installed verified (this host nightly 0.0.0-nightly.20270101 #1650)"))

        // Newer build #1660 WITHOUT ancestry proof -> unknown (never infer membership from increasing build numbers!)
        let newerUnproven = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly.20270101", build: "1650", tag: "nightly-20270101", draft: false)),
            availability: .init(channel: .nightly, state: .upToDate(version: "0.0.0-nightly.20270102", build: "1660")),
            installed: .init(channel: .nightly, version: "0.0.0-nightly.20270102", build: "1660")
        )
        let evNewer = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: newerUnproven)
        #expect(evNewer.installed == .unknown(host: .init(channel: .nightly, version: "0.0.0-nightly.20270102", build: "1660")))
        #expect(evNewer.availability == .unknown)

        // Different device is distinguished from this host
        let otherDevice = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly.20270101", build: "1650", tag: "nightly-20270101", draft: false)),
            installed: .init(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650", device: .otherDevice(name: "Studio"))
        )
        let evOther = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: otherDevice)
        #expect(evOther.installed == .differentDevice(device: "Studio", host: .init(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650")))
        #expect(evOther.compactLine.contains("installed other device Studio (nightly 0.0.0-nightly.20270101 #1650)"))
    }

    @Test func unknownStaysUnknownWithoutTrustedSources() throws {
        let pr = OrchestratorPullRequest(number: 51, url: "https://github.com/shepherd-app/shepherd/pull/51",
                                         merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "nightly")
        let (lead, id, _) = try makeChange(pr: pr, verifiedCommit: shaA, merged: true, repoKey: shepherdRepo)

        // Publication unknown, availability unknown, host known -> installed stays unknown with host label
        let delivery = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: nil,
            availability: nil,
            installed: .init(channel: .nightly, version: "0.0.0-nightly.20261231", build: "1643")
        )
        let ev = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: delivery)
        #expect(ev.publication == .unknown)
        #expect(ev.availability == .unknown)
        #expect(ev.installed == .unknown(host: .init(channel: .nightly, version: "0.0.0-nightly.20261231", build: "1643")))
        #expect(ev.compactLine.contains("publish unknown | available unknown | installed unknown (host nightly 0.0.0-nightly.20261231 #1643)"))

        // Publication for a different commit SHA is ignored (stays unknown)
        let wrongCommit = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaC, state: .published(version: "0.0.0-nightly", build: "1650", tag: "nightly-1", draft: false))
        )
        let evWrong = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: wrongCommit)
        #expect(evWrong.publication == .unknown)
    }

    @Test func failedBuildDraftAndBuildingStates() throws {
        let pr = OrchestratorPullRequest(number: 52, url: "https://github.com/shepherd-app/shepherd/pull/52",
                                         merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "nightly")
        let (lead, id, _) = try makeChange(pr: pr, verifiedCommit: shaA, merged: true, repoKey: shepherdRepo)
        let host = OrchestratorEvidenceDelivery.InstalledObservation(channel: .nightly, version: "0.0.0-nightly", build: "1643")

        // Failed release build
        let failed = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .failed(reason: "notarization failed")),
            installed: host
        )
        let evFailed = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: failed)
        #expect(evFailed.publication == .failed(channel: .nightly, reason: "notarization failed"))
        #expect(evFailed.availability == .notAvailable(reason: "publication failed"))
        #expect(evFailed.installed == .notInstalled(host: .init(channel: .nightly, version: "0.0.0-nightly", build: "1643"), expectedVersion: nil, expectedBuild: nil))

        // Draft release is NOT published
        let draft = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly", build: "1650", tag: "nightly-1", draft: true)),
            installed: host
        )
        let evDraft = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: draft)
        #expect(evDraft.publication == .notPublished)
        #expect(evDraft.availability == .notAvailable(reason: "not published"))

        // Building in progress
        let building = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .building(runID: "9981")),
            installed: host
        )
        let evBuilding = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: building)
        #expect(evBuilding.publication == .building(channel: .nightly, runID: "9981"))
        #expect(evBuilding.availability == .notAvailable(reason: "build in progress"))
    }

    @Test func differentChannelsReportedExplicitly() throws {
        let pr = OrchestratorPullRequest(number: 53, url: "https://github.com/shepherd-app/shepherd/pull/53",
                                         merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "nightly")
        let (lead, id, _) = try makeChange(pr: pr, verifiedCommit: shaA, merged: true, repoKey: shepherdRepo)

        // Merged to nightly, but host runs stable channel
        let delivery = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly.20270101", build: "1650", tag: "nightly-1", draft: false)),
            availability: .init(channel: .stable, state: .available(version: "0.5.0", build: "1600")),
            installed: .init(channel: .stable, version: "0.5.0", build: "1600")
        )
        let ev = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: delivery)
        #expect(ev.availability == .differentChannel(expected: .nightly, observed: .stable))
        #expect(ev.installed == .differentChannel(expected: .nightly, host: .init(channel: .stable, version: "0.5.0", build: "1600")))
        #expect(ev.compactLine.contains("available different channel (expected nightly, host stable)"))
        #expect(ev.compactLine.contains("installed different channel (expected nightly, host stable 0.5.0 #1600)"))
    }

    @Test func rollbackDetectedAcrossPublicationAvailabilityAndInstalled() throws {
        let pr = OrchestratorPullRequest(number: 54, url: "https://github.com/shepherd-app/shepherd/pull/54",
                                         merged: false, head: shaA, checks: .passed, availability: .open, baseRefName: "nightly")
        let (lead, id, _) = try makeChange(pr: pr, verifiedCommit: shaA, merged: true, repoKey: shepherdRepo)

        // 1. Publication rolled back
        let pubRollback = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .rolledBack(version: "0.0.0-nightly.20270101", build: "1650", reason: "reverted")),
            installed: .init(channel: .nightly, version: "0.0.0-nightly.20261231", build: "1643")
        )
        let evPub = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: pubRollback)
        #expect(evPub.publication == .rolledBack(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650", reason: "reverted"))
        #expect(evPub.availability == .rolledBack(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650"))
        #expect(evPub.installed == .rolledBack(host: .init(channel: .nightly, version: "0.0.0-nightly.20261231", build: "1643"), previousBuild: nil))

        // 2. Installed rolled back from previously observed higher build
        let instRollback = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly.20270101", build: "1650", tag: "nightly-1", draft: false)),
            availability: .init(channel: .nightly, state: .available(version: "0.0.0-nightly.20270101", build: "1650")),
            installed: .init(channel: .nightly, version: "0.0.0-nightly.20261231", build: "1643", previousBuild: "1650")
        )
        let evInst = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: instRollback)
        #expect(evInst.installed == .rolledBack(host: .init(channel: .nightly, version: "0.0.0-nightly.20261231", build: "1643"), previousBuild: "1650"))
        #expect(evInst.compactLine.contains("installed rolled back (host nightly 0.0.0-nightly.20261231 #1643, was #1650)"))

        // 3. On-disk bundle downgraded below running build
        let diskRollback = OrchestratorEvidenceDelivery(
            projectRepoKey: shepherdRepo,
            publication: .init(channel: .nightly, commit: shaA, state: .published(version: "0.0.0-nightly.20270101", build: "1650", tag: "nightly-1", draft: false)),
            installed: .init(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1650", diskBuild: "1643")
        )
        let evDisk = OrchestratorWorkEvidence.evaluate(try #require(lead[id]), in: lead, agents: [], delivery: diskRollback)
        #expect(evDisk.installed == .rolledBack(host: .init(channel: .nightly, version: "0.0.0-nightly.20270101", build: "1643"), previousBuild: "1650"))
    }
}
