import Foundation
import Testing
import ShepherdCore

struct OrchestratorPlacementTests {
    let now = Date()
    let remote = OrchestratorRemote(dispatchID: UUID(), hostID: UUID(), name: "Studio", repoKey: "example.org/team/web", commit: String(repeating: "a", count: 40))

    func claimed(repository: OrchestratorRepository? = nil) throws -> OrchestratorLead {
        var lead = OrchestratorLead()
        let number = try lead.add(.init(title: "Ship", brief: "Run", spaceID: SpaceID(), host: "Studio"), at: now)
        let accepted = lead.claimRemote(number, remote: remote, model: "codex:openai/gpt", thinking: .high, repository: repository, at: now)
        #expect(accepted)
        return try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
    }

    @Test func restartAndLateReceiptCannotStartOrReportTwice() throws {
        var lead = try claimed()
        #expect(lead[1]?.requestedHost == "Studio" && lead[1]?.placement?.remote == remote)
        #expect(lead[1]?.threadID == nil && lead[1]?.brief == nil)
        lead.observeRemote(1, dispatch: remote.dispatchID, record: nil, at: now)
        #expect(lead.startable.isEmpty && lead.updates.isEmpty)
        var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender", targetHostID: UUID(),
            state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/ship",
            resultText: "Open PR", createdAt: 0)
        record.orchestratorWork = 1
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        #expect(lead.updates.isEmpty, "wrong destination")
        record.targetHostID = remote.hostID
        let head = String(repeating: "b", count: 40)
        let incomplete = record
        record.remoteAgentID = AgentID()
        record.workerStarted = true
        record.workerRevision = 3
        record.resultBranchFacts = .init(branch: "fleet/ship", head: head)
        for state in [FleetDispatchState.delivering, .done] {
            let omissions: [(inout FleetDispatchRecord) -> Void] = [
                { $0 = incomplete }, { $0.workerStarted = nil }, { $0.workerStarted = false },
                { $0.remoteAgentID = nil }, { $0.workerRevision = nil }, { $0.workerRevision = 0 },
                { $0.branch = nil }, { $0.resultBranchFacts = nil }, { $0.resultText = nil },
                { $0.resultBranchFacts?.branch = "fleet/other" }, { $0.resultBranchFacts?.head = "HEAD" }
            ]
            for omit in omissions {
                var legacy = record
                omit(&legacy)
                legacy.state = state
                let replay = try JSONDecoder().decode(FleetDispatchRecord.self, from: JSONEncoder().encode(legacy))
                var rejected = lead
                rejected.observeRemote(1, dispatch: remote.dispatchID, record: replay, at: now)
                #expect(rejected[1]?.state == .failed && rejected[1]?.followsRemote == false)
                let receipt = rejected[1]?.placement?.remote
                #expect(receipt?.branch == nil && receipt?.head == nil && receipt?.result == nil && receipt?.agentID == nil)
                #expect(rejected.updates.map(\.kind) == [.failed])
                rejected.updates.removeAll()
                rejected = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(rejected))
                rejected.observeRemote(1, dispatch: remote.dispatchID, record: replay, at: now)
                #expect(rejected.updates.isEmpty && rejected.startable.isEmpty)
            }
        }
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        #expect(lead[1]?.state == .inReview && lead.updates.map(\.work) == [1])
        #expect(lead[1]?.branch == nil && lead[1]?.placement?.remote?.branch == "fleet/ship")
        lead.updates.removeAll()
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        #expect(lead[1]?.placement?.remote?.head == head)
        #expect(lead[1]?.placement?.remote?.commit == remote.commit)
        #expect(lead.updates.isEmpty)
    }

    @Test func settledRemoteEdgesKeepTheirMacWithoutBecomingLocalRefs() throws {
        var lead = try claimed(repository: .init(key: remote.repoKey, path: "/scratch"))
        let space = try #require(lead[1]?.spaceID)
        var result = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender", targetHostID: remote.hostID,
            state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/ship",
            remoteAgentID: AgentID(), resultText: "Committed", createdAt: 0)
        result.orchestratorWork = 1
        result.workerStarted = true
        result.workerRevision = 5
        result.resultBranchFacts = .init(branch: "fleet/ship", head: String(repeating: "b", count: 40))
        lead.observeRemote(1, dispatch: remote.dispatchID, record: result, at: now)
        let saved = lead
        let pr = OrchestratorPullRequest(number: 7, url: "https://github.com/team/web/pull/7", merged: false, head: result.resultBranchFacts?.head)
        for host in ["local", UUID().uuidString] {
            let wrong = OrchestratorWork.Draft(title: "Other", brief: "Run", spaceID: space, reviews: 1, host: host)
            #expect(throws: OrchestratorRefusal.self) { try lead.dispatch([(wrong, [])], remoteReviews: [1: pr], at: now) }
            #expect(lead == saved)
        }
        let review = OrchestratorWork.Draft(title: "Review", brief: "Run", spaceID: space, reviews: 1)
        #expect(throws: OrchestratorRefusal.self) { try lead.dispatch([(review, [])], at: now) }
        _ = try lead.dispatch([(review, [])], callID: "review", remoteReviews: [1: pr], at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        _ = try lead.dispatch([(review, [])], callID: "review", at: now)
        let item = try #require(lead[2])
        #expect(lead.work.count == 2 && item.requestedHost == remote.hostID.uuidString)
        #expect(lead.base(of: item) == pr.head && item.remoteReview == pr && item.reviewingPullRequest == pr && item.pinnedReview == pr && lead[1]?.branch == nil)
    }

    @Test func localReviewPinsSourcePullRequestIdentity() throws {
        let space = SpaceID(), producer = AgentID(), sha = String(repeating: "c", count: 40)
        let pr = OrchestratorPullRequest(number: 7, url: "https://github.com/team/web/pull/7", merged: false, head: sha)
        let badPRs = [
            OrchestratorPullRequest(number: 0, url: pr.url, merged: false, head: sha),
            OrchestratorPullRequest(number: 7, url: "", merged: false, head: sha),
            OrchestratorPullRequest(number: 7, url: pr.url, merged: true, head: sha)
        ]
        for bad in badPRs {
            var lead = OrchestratorLead()
            let first = try lead.add(.init(title: "Source", brief: "Work", spaceID: space), at: now)
            _ = lead.claim(first, thread: producer, branch: "topic", repository: .init(key: remote.repoKey, path: "/scratch"), at: now)
            lead.turnEnded(producer, text: "Done", pullRequest: bad, at: now)
            #expect(throws: OrchestratorRefusal.self) {
                try lead.dispatch([(.init(title: "Review", brief: "Check", spaceID: space, reviews: first), [])], at: now)
            }
        }
        var lead = OrchestratorLead()
        let first = try lead.add(.init(title: "Source", brief: "Work", spaceID: space), at: now)
        _ = lead.claim(first, thread: producer, branch: "topic", repository: .init(key: remote.repoKey, path: "/scratch"), at: now)
        lead.turnEnded(producer, text: "Done", pullRequest: pr, at: now)
        _ = try lead.dispatch([(.init(title: "Review", brief: "Check", spaceID: space, reviews: first), [])], at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let item = try #require(lead[2])
        #expect(item.reviewingPullRequest == pr && item.pinnedReview == pr && item.remoteReview == nil && item.reviewingHead == sha)
        // Older persisted local reviews without a pinned source PR decode cleanly with nil pinnedReview.
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        legacy["reviewingPullRequest"] = nil
        let decoded = try JSONDecoder().decode(OrchestratorWork.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(decoded.reviewingPullRequest == nil && decoded.pinnedReview == nil)
    }

    @Test func stopThenResumeDoesNotRedispatch() throws {
        var lead = try claimed()
        _ = lead.stop(at: now)
        _ = lead.resume(at: now)
        lead.observeRemote(1, dispatch: remote.dispatchID, record: nil, at: now)
        #expect(lead.startable.isEmpty && lead.updates.isEmpty && lead[1]?.state == .stopped)
    }

    @Test func replayingAHarnessCallKeepsTheBatchNumbers() throws {
        var lead = OrchestratorLead()
        let draft = OrchestratorWork.Draft(title: "Ship", brief: "Run", spaceID: SpaceID())
        _ = try lead.dispatch([(draft, [])], callID: "c1", at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let replay = try lead.dispatch([(draft, [])], callID: "c1", at: now)
        #expect(replay == [1] && lead.work.count == 1)
    }

    @Test func automaticPrerequisitesStayHereAndNamedChainsRefuseAtomically() throws {
        let space = SpaceID()
        var first = OrchestratorWork.Draft(title: "First", brief: "Run", spaceID: space)
        let second = OrchestratorWork.Draft(title: "Second", brief: "Run", spaceID: space)
        var lead = OrchestratorLead()
        _ = try lead.dispatch([(first, []), (second, ["First"])], at: now)
        #expect(lead.work.map(\.requestedHost) == ["local", "local"])
        let stalePlan = lead.claimRemote(1, remote: remote, model: "m", thinking: .high, at: now)
        #expect(!stalePlan)
        first.host = "Studio"
        let saved = lead
        #expect(throws: OrchestratorRefusal.self) {
            try lead.dispatch([(first, []), (second, ["First"])], at: now)
        }
        #expect(lead == saved)
    }

    @Test func namedConsumerCanUseOneLocalBranchButCannotBecomeARemoteProducer() throws {
        let space = SpaceID()
        let source = OrchestratorWork.Draft(title: "Source", brief: "Run", spaceID: space)
        let consumer = OrchestratorWork.Draft(title: "Next", brief: "Run", spaceID: space, host: remote.hostID.uuidString)
        var lead = OrchestratorLead()
        _ = try lead.dispatch([(source, []), (consumer, ["Source"])], at: now)
        #expect(lead.work.map(\.requestedHost) == ["local", remote.hostID.uuidString])
        let saved = lead
        #expect(throws: OrchestratorRefusal.self) {
            try lead.dispatch([(source, ["W2"])], at: now)
        }
        #expect(throws: OrchestratorRefusal.self) {
            try lead.dispatch([(source, []), (consumer, ["Source", "W1"])], at: now)
        }
        #expect(lead == saved)
    }

    @Test func ambiguousTitleAndWorkingReviewerTargetRefuseTheWholeBatch() throws {
        let space = SpaceID()
        let source = OrchestratorWork.Draft(title: "Source", brief: "Run", spaceID: space)
        var lead = OrchestratorLead()
        let id = try lead.add(source, at: now)
        let thread = AgentID()
        _ = lead.claim(id, thread: thread, branch: "source", at: now)
        let saved = lead
        let collision = OrchestratorWork.Draft(title: "W1", brief: "Run", spaceID: space)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.dispatch([(collision, []), (source, ["w1"])], at: now)
        }
        let review = OrchestratorWork.Draft(title: "Review", brief: "Run", spaceID: space, reviews: 1)
        #expect(throws: OrchestratorRefusal.self) {
            try lead.dispatch([(source, []), (review, [])], at: now)
        }
        #expect(lead == saved && lead[1]?.reviewRounds == 0)
    }

    @Test func checkingIsReservedAndAConfirmedTurnCanResolveUncertainty() throws {
        var lead = try claimed()
        var report = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender", targetHostID: remote.hostID,
            state: .preparing, title: "Ship", task: "Run", repoKey: remote.repoKey, commitSHA: remote.commit, createdAt: 0)
        report.orchestratorWork = 1
        report.checkingDelivery = true
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .waiting && lead.startable.isEmpty && lead[1]?.detail.contains("Checking") == true)
        report.state = .heldRestart
        report.checkingDelivery = nil
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .needsYou)
        var stopped = lead
        _ = stopped.stop(at: now)
        _ = stopped.resume(at: now)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        report.state = .running
        report.workerRevision = 3
        report.branch = "fleet/ship"
        report.remoteAgentID = AgentID()
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .waiting && lead.updates.isEmpty)
        report.workerStarted = true
        report.workerRevision = 4
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .working)
        report.state = .delivering
        report.resultText = "Complete"
        report.resultBranchFacts = .init(branch: "fleet/ship", head: remote.commit)
        report.workerRevision = 2
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .working)
        report.workerRevision = 5
        for _ in 0..<2 {
            lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
            stopped.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        }
        #expect(lead.updates.map(\.text) == ["Complete"])
        #expect(stopped.updates.isEmpty && stopped[1]?.state == .stopped)
    }

    @Test func olderWaitingWorkStaysLocal() throws {
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Old", brief: "Run", spaceID: SpaceID()), at: now)
        let item = try #require(lead[1])
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        old["requestedHost"] = nil
        let restored = try JSONDecoder().decode(OrchestratorWork.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(restored.requestedHost == nil && restored.placement == nil)
    }
}
