import Foundation
import Testing
import ShepherdCore

struct OrchestratorPlacementTests {
    let now = Date()
    let remote = OrchestratorRemote(dispatchID: UUID(), hostID: UUID(), name: "Studio", repoKey: "example.org/team/web", commit: String(repeating: "a", count: 40))

    @Test func assignmentAttemptsSurviveRestartWithoutGrantingLegacyReceipts() throws {
        func roundTrip(_ receipt: OrchestratorRemote) throws -> OrchestratorRemote {
            try JSONDecoder().decode(OrchestratorRemote.self, from: JSONEncoder().encode(receipt))
        }
        #expect(try roundTrip(remote) == remote)
        var held = remote
        held.assignmentAttempt = UUID()
        held.previousAttempt = UUID()
        held.previousWasSend = false
        held.heldUnsent = true
        #expect(try roundTrip(held) == held)
    }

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
            state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey, commitSHA: remote.commit, branch: "fleet/ship", model: "codex:openai/gpt", thinking: "high",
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
                { $0.model = "other" }, { $0.thinking = "off" }, { $0.model = nil }, { $0.thinking = nil },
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
            model: "codex:openai/gpt", thinking: "high", remoteAgentID: AgentID(), resultText: "Committed", createdAt: 0)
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

    @Test func legacyResultsRequireAnExactStoredReceiptWithoutRecreatingConsumedReports() throws {
        var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender",
            targetHostID: remote.hostID, state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey,
            commitSHA: remote.commit, branch: "fleet/ship", model: "codex:openai/gpt", thinking: "high", remoteAgentID: AgentID(), resultText: "report", createdAt: 0)
        record.orchestratorWork = 1
        record.workerRevision = 5
        record.workerStarted = true
        record.resultBranchFacts = .init(branch: "fleet/ship", head: String(repeating: "d", count: 40))
        for kind in [OrchestratorWork.Kind.change, .research, .review] {
            for consumed in [true, false] {
                var lead = try claimed()
                lead.work[0].kind = kind
                lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
                if consumed { lead.updates.removeAll() }
                var legacy = try #require(lead[1]?.placement?.remote)
                legacy.verifiedLaunch = nil
                lead.work[0].placement = .fleet(legacy)
                lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
                let item = lead.work[0]
                #expect(item.needsOutcomeValidation)
                let changes: [(inout FleetDispatchRecord) -> Void] = [
                    { $0.model = "other" }, { $0.thinking = "off" }, { $0.model = nil }, { $0.thinking = nil },
                    { $0.workerStarted = nil }, { $0.workerRevision = 6 }, { $0.resultText = "different" },
                    { $0.resultBranchFacts?.head = nil }, { $0.branch = "fleet/other" }, { $0.repoKey = "other" }
                ]
                for change in changes {
                    var bad = record
                    change(&bad)
                    var rejected = lead
                    rejected.validateOutcome(item, record: bad, at: now)
                    rejected.validateOutcome(item, record: record, at: now)
                    #expect(rejected[1]?.state == .failed && rejected[1]?.placement?.remote?.result == nil)
                    #expect(rejected.updates.map(\.kind) == (consumed ? [] : [.failed]))
                    let reminders = rejected.unattended()
                    #expect(reminders.isEmpty)
                }
                let before = lead.updates
                lead.validateOutcome(item, record: record, at: now)
                lead.validateOutcome(item, record: record, at: now)
                #expect(lead.updates == before && lead[1]?.needsOutcomeValidation == false)
                #expect(lead[1]?.state == (kind == .change ? .inReview : .done))
            }
        }
    }

    @Test func legacyMergedOutcomeCannotAuthorizeDependentsOrReports() throws {
        var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender",
            targetHostID: remote.hostID, state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey,
            commitSHA: remote.commit, branch: "fleet/ship", model: "codex:openai/gpt", thinking: "high", remoteAgentID: AgentID(), resultText: "report", createdAt: 0)
        record.orchestratorWork = 1
        record.workerRevision = 5
        record.workerStarted = true
        let head = String(repeating: "d", count: 40)
        record.resultBranchFacts = .init(branch: "fleet/ship", head: head)
        var lead = try claimed()
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        let verified = try #require(lead[1])
        #expect(verified.needsOutcomeValidation == false)
        let mergedPR = OrchestratorPullRequest(number: 8, url: "https://github.com/team/web/pull/8", merged: true, head: head)
        let applied = lead.observeRemotePull(verified, mergedPR, at: now)
        #expect(applied)
        #expect(lead[1]?.state == .merged)
        // Strip the proof: state written before launch validation carried no verifiedLaunch.
        var legacy = try #require(lead[1]?.placement?.remote)
        legacy.verifiedLaunch = nil
        lead.work[0].placement = .fleet(legacy)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let item = try #require(lead[1])
        #expect(item.needsOutcomeValidation)
        let next = try lead.add(.init(title: "Next", brief: "Run", spaceID: SpaceID(), after: [1]), at: now)
        #expect(lead.blocker(of: try #require(lead[next])) == "Verifying W1 on Fleet")
        #expect(lead.startable.isEmpty)
        #expect(lead.claimRemote(next, remote: remote, model: "m", thinking: .off, at: now) == false)
        var bad = record
        bad.model = "other"
        var rejected = lead
        rejected.validateOutcome(item, record: bad, at: now)
        #expect(rejected[1]?.state == .failed && rejected[1]?.placement?.remote?.result == nil)
        #expect(rejected[1]?.pullRequest == nil)
        let before = lead.updates
        lead.validateOutcome(item, record: record, at: now)
        #expect(lead[1]?.state == .merged && lead[1]?.needsOutcomeValidation == false)
        #expect(lead.updates == before)
        #expect(lead.blocker(of: try #require(lead[next])) == nil)
        // A merge with no stored worker outcome is a settlement, not an outcome to validate.
        var bare = try #require(lead[1]?.placement?.remote)
        bare.result = nil
        bare.verifiedLaunch = nil
        lead.work[0].placement = .fleet(bare)
        #expect(lead[1]?.needsOutcomeValidation == false)
    }

    @Test func trimKeepsMergedWorkAwaitingOutcomeValidation() throws {
        var lead = OrchestratorLead()
        var ids: [Int] = []
        for n in 1...61 {
            let space = SpaceID()
            let id = try lead.add(.init(title: "Ship \(n)", brief: "Run", spaceID: space), at: now)
            let dispatch = UUID()
            let host = UUID()
            let placement = OrchestratorRemote(dispatchID: dispatch, hostID: host, name: "Studio", repoKey: "example.org/team/web", commit: String(repeating: "a", count: 40))
            let claimedRemote = lead.claimRemote(id, remote: placement, model: "m", thinking: .off, at: now)
            #expect(claimedRemote)
            var receipt = FleetDispatchRecord(id: dispatch, parentHostID: UUID(), parentHostName: "sender",
                targetHostID: host, state: .delivering, title: "Ship", task: "Run", repoKey: placement.repoKey,
                commitSHA: placement.commit, branch: "fleet/ship", model: "m", thinking: "off", remoteAgentID: AgentID(), resultText: "report \(n)", createdAt: 0)
            receipt.orchestratorWork = id
            receipt.workerRevision = 1
            receipt.workerStarted = true
            let tip = String(repeating: "d", count: 40)
            receipt.resultBranchFacts = .init(branch: "fleet/ship", head: tip)
            lead.observeRemote(id, dispatch: dispatch, record: receipt, at: now)
            let current = try #require(lead[id])
            let merged = OrchestratorPullRequest(number: n, url: "https://github.com/team/web/pull/\(n)", merged: true, head: tip)
            let observed = lead.observeRemotePull(current, merged, at: now)
            #expect(observed)
            ids.append(id)
        }
        lead.updates.removeAll()
        // The oldest merge loses its launch proof, as state written before validation has none.
        var legacy = try #require(lead[ids[0]]?.placement?.remote)
        legacy.verifiedLaunch = nil
        lead.work[0].placement = .fleet(legacy)
        #expect(lead[ids[0]]?.needsOutcomeValidation == true)
        let settled = try lead.add(.init(title: "Local", brief: "Run", spaceID: SpaceID()), at: now)
        let count = lead.work.count
        try lead.settle(settled, .stopped, note: "done", at: now)
        #expect(lead.work.count < count)
        #expect(lead[ids[0]] != nil)
    }

    @Test func absentOrEmptyLaunchIdentityNeverCompletesAnOutcome() throws {
        var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender",
            targetHostID: remote.hostID, state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey,
            commitSHA: remote.commit, branch: "fleet/ship", model: "codex:openai/gpt", thinking: "high", remoteAgentID: AgentID(), resultText: "report", createdAt: 0)
        record.orchestratorWork = 1
        record.workerRevision = 5
        record.workerStarted = true
        record.resultBranchFacts = .init(branch: "fleet/ship", head: String(repeating: "d", count: 40))
        // (work model, work thinking, record model, record thinking): agreement on an
        // absent or empty identity is not proof of the launch.
        let identities: [(String?, String?, String?, String?)] = [
            (nil, nil, nil, nil),
            ("", "high", "", "high"),
            ("codex:openai/gpt", nil, "codex:openai/gpt", nil),
            ("codex:openai/gpt", "high", "", "high"),
            ("", "high", "codex:openai/gpt", "high"),
            ("codex:openai/gpt", "high", "codex:openai/gpt", ""),
        ]
        for (workModel, workThinking, recordModel, recordThinking) in identities {
            var lead = try claimed()
            lead.work[0].model = workModel
            lead.work[0].thinking = workThinking.flatMap(ThinkingLevel.init(rawValue:))
            var attempt = record
            attempt.model = recordModel
            attempt.thinking = recordThinking
            lead.observeRemote(1, dispatch: remote.dispatchID, record: attempt, at: now)
            #expect(lead[1]?.state == .failed, "identity \(String(describing: workModel))/\(String(describing: workThinking))")
            #expect(lead[1]?.placement?.remote?.verifiedLaunch == nil)
        }
    }

    @Test func corruptLaunchProofFailsClosedIntoQuarantine() throws {
        var proof = remote
        proof.result = "report"
        let valid = try JSONEncoder().encode(proof)
        var object = try #require(JSONSerialization.jsonObject(with: valid) as? [String: Any])
        let corrupt: [Any] = [
            NSNull(),
            ["model": NSNull(), "thinking": "off"],
            ["model": "m", "thinking": NSNull()],
            ["model": "", "thinking": "off"],
            ["model": "m", "thinking": ""],
            ["model": "m"],
        ]
        for evil in corrupt {
            object["verifiedLaunch"] = evil
            let decoded = try JSONDecoder().decode(OrchestratorRemote.self, from: JSONSerialization.data(withJSONObject: object))
            #expect(decoded.verifiedLaunch == nil, "evil \(evil)")
        }
        object["verifiedLaunch"] = ["model": "m", "thinking": "off"]
        let decoded = try JSONDecoder().decode(OrchestratorRemote.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.verifiedLaunch != nil)
    }

    @Test func quarantinedMergedWorkCanBeAbandonedButNeverFinished() throws {
        var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender",
            targetHostID: remote.hostID, state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey,
            commitSHA: remote.commit, branch: "fleet/ship", model: "codex:openai/gpt", thinking: "high", remoteAgentID: AgentID(), resultText: "report", createdAt: 0)
        record.orchestratorWork = 1
        record.workerRevision = 5
        record.workerStarted = true
        let head = String(repeating: "d", count: 40)
        record.resultBranchFacts = .init(branch: "fleet/ship", head: head)
        var lead = try claimed()
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        let verified = try #require(lead[1])
        let mergedPR = OrchestratorPullRequest(number: 8, url: "https://github.com/team/web/pull/8", merged: true, head: head)
        let applied = lead.observeRemotePull(verified, mergedPR, at: now)
        #expect(applied)
        var legacy = try #require(lead[1]?.placement?.remote)
        legacy.verifiedLaunch = nil
        lead.work[0].placement = .fleet(legacy)
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let item = try #require(lead[1])
        #expect(item.needsOutcomeValidation)
        #expect(lead.updates.map(\.kind) == [.finished])
        #expect(throws: OrchestratorRefusal.self) { try lead.settle(1, .needsYou, note: "wait", at: now) }
        #expect(throws: OrchestratorRefusal.self) { try lead.settle(1, .done, note: "done", at: now) }
        let next = try lead.add(.init(title: "Next", brief: "Run", spaceID: SpaceID(), after: [1]), at: now)
        try lead.settle(1, .stopped, note: "abandoned", at: now)
        #expect(lead[1]?.state == .stopped && lead.updates.isEmpty)
        #expect(lead[1]?.placement?.remote?.result == nil && lead[1]?.placement?.remote?.head == nil && lead[1]?.pullRequest == nil)
        #expect(lead.blocker(of: try #require(lead[next])) == "W1 didn’t finish")
        // A verified merge still refuses every settle: there is nothing to abandon.
        var settled = try claimed()
        settled.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        let current = try #require(settled[1])
        let confirmed = settled.observeRemotePull(current, mergedPR, at: now)
        #expect(confirmed)
        #expect(throws: OrchestratorRefusal.self) { try settled.settle(1, .stopped, note: "abandoned", at: now) }
    }

    @Test func settlingQuarantinedWorkDropsUnverifiedClaims() throws {
        var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender",
            targetHostID: remote.hostID, state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey,
            commitSHA: remote.commit, branch: "fleet/ship", model: "codex:openai/gpt", thinking: "high", remoteAgentID: AgentID(), resultText: "report", createdAt: 0)
        record.orchestratorWork = 1
        record.workerRevision = 5
        record.workerStarted = true
        record.resultBranchFacts = .init(branch: "fleet/ship", head: String(repeating: "d", count: 40))
        var lead = try claimed()
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        var legacy = try #require(lead[1]?.placement?.remote)
        legacy.verifiedLaunch = nil
        lead.work[0].placement = .fleet(legacy)
        #expect(lead[1]?.needsOutcomeValidation == true)
        try lead.settle(1, .needsYou, note: "person decides", at: now)
        #expect(lead[1]?.state == .needsYou && lead[1]?.needsOutcomeValidation == false)
        #expect(lead[1]?.placement?.remote?.result == nil && lead[1]?.placement?.remote?.head == nil && lead[1]?.pullRequest == nil)
        // Verified rows keep their outcome when the person takes over.
        var settled = try claimed()
        settled.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        try settled.settle(1, .needsYou, note: "person decides", at: now)
        #expect(settled[1]?.placement?.remote?.result != nil && settled[1]?.placement?.remote?.head != nil)
    }

    @Test func stopThenResumeDoesNotRedispatch() throws {
        var lead = try claimed()
        _ = lead.stop(at: now)
        _ = lead.resume(at: now)
        lead.observeRemote(1, dispatch: remote.dispatchID, record: nil, at: now)
        #expect(lead.startable.isEmpty && lead.updates.isEmpty && lead[1]?.state == .stopped)
    }

    @Test func trimmedDispatchStillBelongsToItsLeadAfterRestart() throws {
        let draft = OrchestratorWork.Draft(title: "Old title", brief: "Old payload", spaceID: SpaceID())
        var lead = OrchestratorLead()
        let batch = try lead.dispatch([(draft, []), (draft, [])], callID: "opaque-call", at: now)
        for id in batch { try lead.settle(id, .done, note: "", at: now) }
        for _ in 0...OrchestratorLead.settledLimit {
            let id = try lead.add(.init(title: "Later", brief: "Work", spaceID: SpaceID()), at: now)
            try lead.settle(id, .done, note: "", at: now)
        }
        #expect(lead.work.count == OrchestratorLead.settledLimit && lead[2] == nil)
        let data = try JSONEncoder().encode(lead)
        let json = String(decoding: data, as: UTF8.self)
        #expect(!json.contains("Old payload") && !json.contains("Old title") && !json.contains("opaque-call"))
        let restarted = try JSONDecoder().decode(OrchestratorLead.self, from: data)
        for original in [lead, restarted] {
            var copy = original
            let numbers = try copy.dispatch([(draft, [])], callID: "opaque-call", at: now)
            #expect(numbers == [1, 2] && copy == original)
        }
        var other = OrchestratorLead()
        let independent = try other.dispatch([(draft, [])], callID: "opaque-call", at: now)
        #expect(independent == [1] && other.work.count == 1)
    }

    @Test func legacyDispatchNumbersSurviveMigration() throws {
        let legacy = Data(#"{"dispatchCalls":{"legacy":[1,2,3]}}"#.utf8)
        let lead = try JSONDecoder().decode(OrchestratorLead.self, from: legacy)
        var restarted = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let numbers = try restarted.dispatch([], callID: "legacy", at: now)
        #expect(numbers == [1, 2, 3] && restarted == lead)
        let fresh = try restarted.add(.init(title: "Later", brief: "Run", spaceID: SpaceID()), at: now)
        #expect(fresh == 4)
    }

    @Test func invalidReceiptRangesAreRejectedBeforeExpansion() throws {
        let key = FleetHash(of: Data("call".utf8)).hex
        for bounds in [[0, 2], [-1, 2], [1, 1], [1, Int.max], [1, 65538], [3, 5]] {
            let data = try JSONSerialization.data(withJSONObject: ["nextNumber": 4, "dispatchReceipts": [key: bounds]])
            #expect(throws: DecodingError.self) { try JSONDecoder().decode(OrchestratorLead.self, from: data) }
        }
    }

    @Test func oldDispatchBoundaryAllowsFreshCallsWithoutEvictingOldOnes() throws {
        let calls = Dictionary(uniqueKeysWithValues: (1...4096).map { ("call-\($0)", [$0]) })
        let legacy = try JSONEncoder().encode(["dispatchCalls": calls])
        var lead = try JSONDecoder().decode(OrchestratorLead.self, from: legacy)
        let draft = OrchestratorWork.Draft(title: "Ship", brief: "Run", spaceID: SpaceID())
        let fresh = try lead.dispatch([(draft, [])], callID: "new", at: now)
        let replay = try lead.dispatch([(draft, [])], callID: "call-1", at: now)
        #expect(fresh == [4097] && replay == [1] && lead.work.count == 1)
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
            state: .preparing, title: "Ship", task: "Run", repoKey: remote.repoKey, commitSHA: remote.commit, model: "codex:openai/gpt", thinking: "high", createdAt: 0)
        report.orchestratorWork = 1
        report.checkingDelivery = true
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .waiting && lead.startable.isEmpty && lead[1]?.detail.contains("Checking") == true)
        report.state = .heldRestart
        report.checkingDelivery = nil
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead[1]?.state == .needsYou)
        #expect(lead.isBusy && lead.startable.isEmpty)
        var held = lead
        try held.settle(1, .needsYou, note: "Wait for approval", at: now)
        #expect(!held.isBusy)
        var stopped = lead
        for state in [OrchestratorWork.State.done, .failed, .inReview, .needsYou] {
            let id = try stopped.add(.init(title: state.rawValue, brief: "Run", spaceID: SpaceID()), at: now)
            switch state {
            case .done, .needsYou:
                try stopped.settle(id, state, note: "Keep", at: now)
            case .failed:
                stopped.refusePlacement(id, "Keep", at: now)
            case .inReview:
                let thread = AgentID()
                let claimed = stopped.claim(id, thread: thread, branch: "fleet/\(id)", at: now)
                #expect(claimed)
                let started = stopped.started(id, thread: thread, model: nil)
                #expect(started)
                stopped.turnEnded(thread, text: "Keep", pullRequest: nil, at: now)
            default:
                Issue.record("Unsupported state in the settled-work fixture: \(state.rawValue)")
            }
        }
        let settled = Array(stopped.work.dropFirst())
        _ = stopped.stop(at: now)
        #expect(!stopped.isBusy && stopped[1]?.state == .stopped)
        stopped = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(stopped))
        let interrupted = stopped.resume(at: now)
        #expect(interrupted.isEmpty && stopped.startable.isEmpty)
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
        lead = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        report.workerRevision = 4
        let running = lead
        let conflict = report
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead == running && lead.updates.isEmpty)
        report.model = "other"
        lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        #expect(lead == running)
        report = conflict
        report.workerRevision = 5
        for _ in 0..<2 {
            lead.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
            held.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
            stopped.observeRemote(1, dispatch: remote.dispatchID, record: report, at: now)
        }
        #expect(lead.updates.map(\.text) == ["Complete"])
        #expect(held[1]?.state == .needsYou && held[1]?.detail == "Wait for approval" && held.updates.isEmpty)
        #expect(Array(stopped.work.dropFirst()) == settled && !stopped.isBusy)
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

    @Test func remotePullCheckOnlyTransitionsPreservePlacement() throws {
        var record = FleetDispatchRecord(id: remote.dispatchID, parentHostID: UUID(), parentHostName: "sender",
            targetHostID: remote.hostID, state: .delivering, title: "Ship", task: "Run", repoKey: remote.repoKey,
            commitSHA: remote.commit, branch: "fleet/ship", model: "codex:openai/gpt", thinking: "high", remoteAgentID: AgentID(), resultText: "report", createdAt: 0)
        record.orchestratorWork = 1
        record.workerRevision = 5
        record.workerStarted = true
        let head = String(repeating: "d", count: 40)
        record.resultBranchFacts = .init(branch: "fleet/ship", head: head)
        var lead = try claimed()
        lead.observeRemote(1, dispatch: remote.dispatchID, record: record, at: now)
        #expect(lead[1]?.state == .inReview)
        let before = try #require(lead[1]?.placement)
        let url = "https://github.com/team/web/pull/8"
        let seen = OrchestratorPullRequest(number: 8, url: url, merged: false, head: head, checks: .pending, availability: .open)
        let discovered = lead.observeRemotePull(try #require(lead[1]), seen, at: now)
        #expect(discovered)
        // CI finishes: same PR, only checks change.
        var passed = seen
        passed.checks = .passed
        let finished = lead.observeRemotePull(try #require(lead[1]), passed, at: now)
        #expect(finished)
        #expect(lead[1]?.placement == before)
        #expect(lead[1]?.pullRequest?.checks == .passed)
        // A partial read clears checks but keeps the PR identity.
        var cleared = passed
        cleared.checks = nil
        let partial = lead.observeRemotePull(try #require(lead[1]), cleared, at: now)
        #expect(partial)
        #expect(lead[1]?.placement == before)
        #expect(lead[1]?.pullRequest?.checks == nil)
        #expect(lead[1]?.pullRequest?.number == 8 && lead[1]?.pullRequest?.head == head)
        // An outage keeps the identity, never the green checks.
        let gap = lead.observeRemotePull(try #require(lead[1]), nil, at: now)
        #expect(gap)
        #expect(lead[1]?.placement == before)
        #expect(lead[1]?.pullRequest?.availability == nil)
        #expect(lead[1]?.pullRequest?.number == 8 && lead[1]?.pullRequest?.head == head)
        // Recovery applies again.
        let recovered = lead.observeRemotePull(try #require(lead[1]), passed, at: now)
        #expect(recovered)
        #expect(lead[1]?.placement == before)
        // Actual identity changes refuse: a moved head, another PR.
        var moved = passed
        moved.head = String(repeating: "e", count: 40)
        let movedHead = lead.observeRemotePull(try #require(lead[1]), moved, at: now)
        #expect(!movedHead)
        var other = passed
        other.number = 9
        other.url = "https://github.com/team/web/pull/9"
        let otherPR = lead.observeRemotePull(try #require(lead[1]), other, at: now)
        #expect(!otherPR)
        #expect(lead[1]?.pullRequest == passed && lead[1]?.placement == before)
    }
}
