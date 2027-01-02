import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

@Suite struct OrchestratorWakeTests {
    let now = Date(timeIntervalSince1970: 100)
    let worker = AgentID()
    let space = SpaceID()

    func fixture() throws -> OrchestratorLead {
        var lead = OrchestratorLead()
        try lead.add(.init(title: "A", brief: "Make", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "a", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Done", pullRequest: .init(number: 1, url: "a", merged: false, head: "abc"), at: now)
        return lead
    }

    @Test func legacyPendingReportUsesOriginalTimeOnlyOnExactAcknowledgement() throws {
        var lead = try fixture()
        lead.work[0].reportedAt = nil
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: true, head: "abc"), at: now.addingTimeInterval(50))
        wake.acknowledgeNews(in: &lead)
        #expect(lead[1]?.reportedAt == now)
        #expect(lead[1]?.reportReceipt == wake.operation)
        lead.work[0].reportedAt = nil
        #expect(lead.retirableThreads.isEmpty)
    }

    @Test func legacyEmptyCompletionIsNotAReceipt() throws {
        var lead = try fixture()
        lead.updates[0].text = ""
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: true, head: "abc"), at: now)
        wake.acknowledgeNews(in: &lead)
        #expect(lead[1]?.reportReceipt == nil)
        #expect(lead[1]?.retirementIssue != nil)
        #expect(lead.retirableThreads.isEmpty)
    }

    @Test func longChangesKeepProofOfTheMiddleAcrossRestart() throws {
        func finished(_ middle: String) throws -> OrchestratorLead {
            var lead = OrchestratorLead()
            try lead.add(.init(title: "A", brief: "Make", spaceID: space), at: now)
            _ = lead.claim(1, thread: worker, branch: "a", at: now)
            _ = lead.started(1, thread: worker, model: nil)
            let reply = "Summary\n" + middle + String(repeating: "x", count: OrchestratorUpdate.textLimit)
            lead.turnEnded(worker, text: reply, pullRequest: nil, at: now)
            return try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        }
        let first = try finished("A"), second = try finished("B")
        #expect(first.updates == second.updates)
        #expect(first[1]?.reviewArchive != nil)
        #expect(first[1]?.reportDigests?.count == 1)
        #expect(first[1]?.reportDigests != second[1]?.reportDigests)
    }

    @Test func retirementNeedsAnExactReceiptAndReleasedDependencies() throws {
        var lead = try fixture()
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: true, head: "abc"), at: now)
        #expect(lead.retirableThreads.isEmpty)
        #expect(lead.updates == wake.news)
        var stale = lead
        stale.updates[0].deliveryID = UUID()
        wake.acknowledgeNews(in: &stale)
        #expect(stale[1]?.reportReceipt == nil && stale.retirableThreads.isEmpty)
        wake.acknowledgeNews(in: &lead)
        let next = try lead.add(.init(title: "Next", brief: "Read", spaceID: space, after: [1]), at: now)
        #expect(lead.retirableThreads.isEmpty)
        try lead.settle(next, .stopped, note: "Cancelled", at: now)
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored.retirableThreads == [worker])
        #expect(restored[1]?.reportReceipt == wake.operation)
        restored.stopped = true
        #expect(restored.retirableThreads.isEmpty)
        restored.stopped = false
        restored.threadGone(worker, at: now)
        #expect(restored.retirableThreads.isEmpty)
        #expect(restored[1]?.pullRequest?.url == "a" && restored[1]?.reportReceipt == wake.operation)
    }

    @Test func supersessionRequiresTheSameVerifiedCommitOnAMergedChange() throws {
        var lead = try fixture()
        let commit = String(repeating: "a", count: 40)
        lead.commitVerified(worker, commit: commit)
        lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: commit, availability: .closed), at: now)
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
        wake.acknowledgeNews(in: &lead)
        try lead.settle(1, .stopped, note: "Superseded by W2", at: now)
        #expect(lead.retirableThreads.isEmpty)
        let replacement = AgentID()
        let id = try lead.add(.init(title: "Replacement", brief: "Make", spaceID: space), at: now)
        _ = lead.claim(id, thread: replacement, branch: "b", at: now)
        _ = lead.started(id, thread: replacement, model: nil)
        lead.pullRequestSeen(replacement, .init(number: 2, url: "b", merged: true, head: commit), at: now)
        #expect(lead.retirableThreads == [worker])
    }

    @Test func durableOperationsNeverAbsorbNewerNewsOrRevisions() throws {
        var lead = try fixture()
        let news = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        #expect(news.reminders.isEmpty)
        let other = AgentID()
        try lead.add(.init(title: "B", brief: "Make", spaceID: space), at: now)
        _ = lead.claim(2, thread: other, branch: "b", at: now)
        _ = lead.started(2, thread: other, model: nil)
        lead.turnFailed(other, "Failed", at: now)
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let replay = try #require(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()))
        #expect(replay.operation == news.operation)
        #expect(replay.news == news.news)
        #expect(replay.report?.batch == news.report?.batch)
        #expect(replay.report?.batch.id == news.operation)
        var stale = restored
        stale.threadGone(worker, at: now)
        #expect(!replay.matches(stale))
        var stopped = restored
        _ = stopped.stop(at: now)
        #expect(!replay.matches(stopped))
        restored.updates.removeAll { replay.news.contains($0) }
        let next = try #require(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()))
        #expect(next.operation != replay.operation)
        #expect(next.news.map(\.work) == [2])
        restored.updates.removeAll()
        let reminder = try #require(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()))
        var rebooted = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(restored))
        #expect(reminder.matches(rebooted))
        rebooted.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "next"), at: now)
        #expect(!reminder.matches(rebooted))
        #expect(rebooted[1]?.reminderID == nil)
        _ = rebooted.stop(at: now)
        #expect(OrchestratorWake.reserve(&rebooted, reconcile: true, newID: UUID()) == nil)
    }

    @Test func interruptedWorkKeepsItsOperationAndRejectsChangedAssignments() throws {
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Change", brief: "Make", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "change", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.work[0].pullRequest = .init(number: 7, url: "pr", merged: false, head: nil, checks: .pending, availability: .open)

        let pane = LeafPane(cwd: "/", agentID: worker)
        let tab = Tab(spaceID: space, order: 0, layout: .leaf(pane))
        var owner = Agent(id: AgentID(), name: "Owner", spaceID: space, tabID: TabID(), paneID: PaneID())
        owner.orchestrator = lead
        var agent = Agent(id: worker, name: "Worker", spaceID: space, tabID: tab.id, paneID: pane.id)
        agent.piSessionID = "conversation"
        var state = ShepherdState(tabs: [tab], agents: [owner, agent])
        let item = try #require(lead[1])
        var attempt = try #require(InterruptedWork(leadID: owner.id, item: item, state: state))

        let operation = UUID()
        let reserved = try #require(attempt.reserve(in: &lead, operation: operation))
        attempt.item = reserved
        state.agents[0].orchestrator = lead
        let wake = try #require(OrchestratorWake.continuation(attempt))
        #expect(wake.operation == operation)
        let restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored[1]?.continuation?.operation == operation)

        var checksOnly = restored
        _ = checksOnly.pullRequestSeen(worker, .init(number: 7, url: "pr", merged: false, head: nil, checks: .passed, availability: .open), at: now)
        #expect(attempt.matches(checksOnly), "A checks refresh does not replace the worker assignment.")

        var firstHead = restored
        _ = firstHead.pullRequestSeen(worker, .init(number: 7, url: "pr", merged: false, head: "abc", availability: .open), at: now)
        #expect(attempt.matches(firstHead), "Learning the first head for the same legacy PR preserves its send fence.")
        #expect(firstHead[1]?.continuation?.operation == operation)

        var staleHead = firstHead
        _ = staleHead.pullRequestSeen(worker, .init(number: 7, url: "pr", merged: false, head: "def", availability: .open), at: now)
        #expect(!attempt.matches(staleHead))
        var closed = firstHead
        _ = closed.pullRequestSeen(worker, .init(number: 7, url: "pr", merged: false, head: "abc", availability: .closed), at: now)
        #expect(!attempt.matches(closed))

        var moved = state
        moved.agents[1].spaceID = SpaceID()
        #expect(!attempt.matches(moved))
        var newConversation = state
        newConversation.agents[1].piSessionID = "replacement"
        #expect(!attempt.matches(newConversation))

        var stopped = restored
        _ = stopped.stop(at: now)
        #expect(!attempt.matches(stopped))
        _ = stopped.resume(at: now)
        #expect(!attempt.matches(stopped))
    }

    @Test func abandonedReportsAreBudgetedAndOnlyOwnedFilesAreSwept() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let store = OrchestratorReports(root: root, owner: worker, archive: UUID())
        func append() throws {
            try store.append(reviewer: 2, thread: worker, target: 1, head: nil, status: .finished, body: "findings")
        }
        try append()
        let dir = store.directory
        let report = dir.appendingPathComponent("001-2.report")
        func temp() -> URL { dir.appendingPathComponent(UUID().uuidString) }
        let orphan = temp(), unknown = temp(), linked = temp(), symlink = temp(), unsafe = temp()
        let arbitrary = dir.appendingPathComponent("personal.report")
        try fm.copyItem(at: report, to: orphan)
        try fm.copyItem(at: report, to: unsafe)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unsafe.path)
        let external = root.appendingPathComponent("external")
        try fm.copyItem(at: report, to: external)
        try fm.linkItem(at: external, to: linked)
        try fm.createSymbolicLink(at: symlink, withDestinationURL: external)
        for url in [unknown, arbitrary] {
            try Data("unrelated".utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        try OrchestratorReports.prune(root: root, keeping: [dir.lastPathComponent])
        #expect(!fm.fileExists(atPath: orphan.path))
        #expect(fm.fileExists(atPath: report.path))
        try OrchestratorReports.prune(root: root, keeping: [])
        #expect(!fm.fileExists(atPath: report.path))
        for url in [external, linked, symlink, unknown, arbitrary, unsafe] { #expect(fm.fileExists(atPath: url.path)) }
        try fm.removeItem(at: symlink)
        for _ in 0..<4 {
            let reserved = temp()
            try Data("partial".utf8).write(to: reserved)
            let handle = try FileHandle(forWritingTo: reserved)
            try handle.truncate(atOffset: 8 * 1024 * 1024)
            try handle.close()
        }
        #expect(throws: OrchestratorRefusal.self) { try append() }
    }

    @Test func removedFirstAndLastKeepStableNumbersForTargetAndReviewer() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Fix", brief: "Build", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "target", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Built", pullRequest: nil, at: now)
        let second = try lead.add(.init(title: "Read", brief: "Check", spaceID: space, reviews: 1), at: now)
        let reader = AgentID()
        _ = lead.claim(second, thread: reader, branch: "r2", at: now)
        lead.turnEnded(reader, text: "Read", pullRequest: nil, at: now)
        // The second admission stands in for a later head's reviewer: same archive, own row.
        let third = try lead.add(.init(title: "Recheck", brief: "Check", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(third, thread: AgentID(), branch: "r3", at: now)
        let archive = try #require(lead[second]?.reviewArchive)
        let store = OrchestratorReports(root: root, owner: worker, archive: archive)
        try store.append(reviewer: second, thread: worker, target: 1, head: "a", status: .finished, body: "A")
        try store.append(reviewer: second, thread: worker, target: 1, head: "a", status: .finished, body: "B")
        try store.append(reviewer: third, thread: worker, target: 1, head: "a", status: .finished, body: "C")
        try fm.removeItem(at: store.directory.appendingPathComponent("001-\(second).report"))
        try fm.removeItem(at: store.directory.appendingPathComponent("003-\(third).report"))
        let target = try #require(lead[1])
        let page = try store.page(work: target, number: 2, offset: 0)
        #expect(page.text == "B" && page.count == 1)
        #expect(!page.render(in: lead).contains("Next:"))
        #expect(throws: OrchestratorRefusal.self) { try store.page(work: target, number: 1, offset: 0) }
        #expect(throws: OrchestratorRefusal.self) { try store.page(work: target, number: 3, offset: 0) }
        let reviewer = try #require(lead[second])
        #expect(try store.page(work: reviewer, number: 2, offset: 0).text == "B")
        #expect(throws: OrchestratorRefusal.self) { try store.page(work: reviewer, number: 1, offset: 0) }
        let other = try #require(lead[third])
        #expect(throws: OrchestratorRefusal.self) { try store.page(work: other, number: 3, offset: 0) }
    }

    @Test func nextWriteAfterGapNeverReusesOrCollides() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Fix", brief: "Build", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "target", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Built", pullRequest: nil, at: now)
        let second = try lead.add(.init(title: "Read", brief: "Check", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(second, thread: AgentID(), branch: "r", at: now)
        let archive = try #require(lead[second]?.reviewArchive)
        let store = OrchestratorReports(root: root, owner: worker, archive: archive)
        try store.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: "A")
        try store.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: "B")
        try fm.removeItem(at: store.directory.appendingPathComponent("001-\(second).report"))
        try fm.removeItem(at: store.directory.appendingPathComponent("002-\(second).report"))
        try store.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: "D")
        let dir = store.directory
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("001-\(second).report").path))
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("002-\(second).report").path))
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("003-\(second).report").path))
        let target = try #require(lead[1])
        #expect(try store.page(work: target, number: 3, offset: 0).text == "D")
        #expect(throws: OrchestratorRefusal.self) { try store.page(work: target, number: 1, offset: 0) }
        #expect(throws: OrchestratorRefusal.self) { try store.page(work: target, number: 2, offset: 0) }
        let reread = OrchestratorReports(root: root, owner: worker, archive: archive)
        try reread.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: "E")
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("004-\(second).report").path))
        #expect(try reread.page(work: target, number: 4, offset: 0).text == "E")
    }

    @Test(arguments: ["gap", "unreadable", "changed", "missing", "legacy"])
    func retirementRequiresEveryExpectedReviewByte(scenario: String) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Fix", brief: "Build", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "target", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Built", pullRequest: nil, at: now)
        let reader = AgentID()
        let id = try lead.add(.init(title: "Read", brief: "Check", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(id, thread: reader, branch: "r", at: now)
        var work = try #require(lead[id])
        let store = OrchestratorReports(root: root, owner: worker, archive: try #require(work.reviewArchive))
        let first = try store.append(reviewer: id, thread: reader, target: 1, head: nil, status: .finished,
                                     body: String(repeating: "a", count: 9200))
        try store.append(reviewer: 3, thread: AgentID(), target: 1, head: nil, status: .finished, body: "Other")
        let last = try store.append(reviewer: id, thread: reader, target: 1, head: nil, status: .finished, body: "Last")
        work.reviewEvidence?[first.number] = first.digest
        work.reviewEvidence?[last.number] = last.digest
        work = try JSONDecoder().decode(OrchestratorWork.self, from: JSONEncoder().encode(work))
        try store.verifyRetainedFindings(work)
        switch scenario {
        case "gap": return
        case "legacy": work.reviewEvidence = nil
        case "missing": try fm.removeItem(at: store.directory.appendingPathComponent("003-\(id).report"))
        default:
            let url = store.directory.appendingPathComponent("001-\(id).report")
            var bytes = try Data(contentsOf: url)
            bytes[bytes.count - 1] = scenario == "unreadable" ? 255 : 98
            try bytes.write(to: url)
            #expect(try store.page(work: work, number: 1, offset: 0).nextOffset != nil)
        }
        #expect(throws: OrchestratorRefusal.self) { try store.verifyRetainedFindings(work) }
    }

    @Test func highestRemovedWithUnreadableCounterRefusesAppendButKeepsReads() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Fix", brief: "Build", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "target", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Built", pullRequest: nil, at: now)
        let second = try lead.add(.init(title: "Read", brief: "Check", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(second, thread: AgentID(), branch: "r", at: now)
        let archive = try #require(lead[second]?.reviewArchive)
        let store = OrchestratorReports(root: root, owner: worker, archive: archive)
        try store.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: "A")
        try store.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: "B")
        try store.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: "C")
        let dir = store.directory
        try fm.removeItem(at: dir.appendingPathComponent("003-\(second).report"))
        try fm.removeItem(at: dir.appendingPathComponent("next"))
        let target = try #require(lead[1])
        #expect(throws: OrchestratorRefusal.self) {
            try store.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: "D")
        }
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("003-\(second).report").path))
        #expect(try store.page(work: target, number: 1, offset: 0).text == "A")
        #expect(try store.page(work: target, number: 2, offset: 0).text == "B")
    }

    @Test func tamperedLowCounterRefusesAppend() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let store = OrchestratorReports(root: root, owner: worker, archive: UUID())
        try store.append(reviewer: 2, thread: worker, target: 1, head: nil, status: .finished, body: "A")
        try store.append(reviewer: 2, thread: worker, target: 1, head: nil, status: .finished, body: "B")
        try Data("1\n".utf8).write(to: store.directory.appendingPathComponent("next"))
        #expect(throws: OrchestratorRefusal.self) {
            try store.append(reviewer: 2, thread: worker, target: 1, head: nil, status: .finished, body: "C")
        }
        #expect(fm.fileExists(atPath: store.directory.appendingPathComponent("002-2.report").path))
    }

    @Test func freshDirectoryStartsAtOneWithoutCounter() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let store = OrchestratorReports(root: root, owner: worker, archive: UUID())
        try store.append(reviewer: 2, thread: worker, target: 1, head: nil, status: .finished, body: "A")
        #expect(fm.fileExists(atPath: store.directory.appendingPathComponent("001-2.report").path))
        #expect(fm.fileExists(atPath: store.directory.appendingPathComponent("next").path))
        let reread = OrchestratorReports(root: root, owner: worker, archive: store.archive)
        try reread.append(reviewer: 2, thread: worker, target: 1, head: nil, status: .finished, body: "B")
        #expect(fm.fileExists(atPath: store.directory.appendingPathComponent("002-2.report").path))
    }

    @Test func pagedNavigationSkipsGaps() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Fix", brief: "Build", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "target", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Built", pullRequest: nil, at: now)
        let second = try lead.add(.init(title: "Read", brief: "Check", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(second, thread: AgentID(), branch: "r", at: now)
        let archive = try #require(lead[second]?.reviewArchive)
        let store = OrchestratorReports(root: root, owner: worker, archive: archive)
        for body in ["A", "B", "C", "D"] {
            try store.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: body)
        }
        try fm.removeItem(at: store.directory.appendingPathComponent("001-\(second).report"))
        try fm.removeItem(at: store.directory.appendingPathComponent("003-\(second).report"))
        let target = try #require(lead[1])
        let page = try store.page(work: target, number: 2, offset: 0)
        #expect(page.text == "B" && page.count == 2)
        #expect(page.render(in: lead).contains("Next: report 4, offset 0."))
        let last = try store.page(work: target, number: 4, offset: 0)
        #expect(last.text == "D" && !last.render(in: lead).contains("Next:"))
    }

    @Test func firstAccessibleReportRespectsViewAndGaps() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        var lead = OrchestratorLead()
        try lead.add(.init(title: "Fix", brief: "Build", spaceID: space), at: now)
        _ = lead.claim(1, thread: worker, branch: "target", at: now)
        _ = lead.started(1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Built", pullRequest: nil, at: now)
        let second = try lead.add(.init(title: "Read", brief: "Check", spaceID: space, reviews: 1), at: now)
        let reader = AgentID()
        _ = lead.claim(second, thread: reader, branch: "r2", at: now)
        lead.turnEnded(reader, text: "Read", pullRequest: nil, at: now)
        let third = try lead.add(.init(title: "Recheck", brief: "Check", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(third, thread: AgentID(), branch: "r3", at: now)
        let archive = try #require(lead[second]?.reviewArchive)
        let store = OrchestratorReports(root: root, owner: worker, archive: archive)
        #expect(store.first(work: try #require(lead[1])) == nil)
        try store.append(reviewer: second, thread: worker, target: 1, head: nil, status: .finished, body: "A")
        try store.append(reviewer: third, thread: worker, target: 1, head: nil, status: .finished, body: "C")
        try fm.removeItem(at: store.directory.appendingPathComponent("001-\(second).report"))
        #expect(store.first(work: try #require(lead[1])) == 2)
        #expect(store.first(work: try #require(lead[second])) == nil)
        #expect(store.first(work: try #require(lead[third])) == 2)
        let foreign = OrchestratorReports(root: root, owner: worker, archive: UUID())
        #expect(foreign.first(work: try #require(lead[1])) == nil)
    }

    @Test func exhaustedReminderNamesHumanDecisionInsteadOfStrandedReviewer() throws {
        var lead = try fixture()
        let draft = OrchestratorWork.Draft(title: "Reader", brief: "Read", spaceID: space, reviews: 1)
        let first = try lead.add(draft, at: now)
        try lead.settle(first, .stopped, note: "Stopped", at: now)
        var queued = draft
        queued.after = [first]
        try lead.add(queued, at: now)
        lead.updates.removeAll()
        let line = OrchestratorText.line(try #require(lead.awaitingAttention.first), in: lead, agents: [])
        #expect(line.contains("Review limit reached") && line.contains("needs_you"))
        #expect(!line.contains("linked reviewer"))
    }

    @Test func lateAcknowledgementRetiresOnlyUnchangedReports() throws {
        var lead = try fixture()
        let reader = AgentID()
        let id = try lead.add(.init(title: "Review", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(id, thread: reader, branch: nil, at: now)
        lead.turnEnded(reader, text: "Approved", pullRequest: nil, at: now)
        let old = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
        #expect(old.news.map(\.work) == [1, id])
        lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "def"), at: now)
        #expect(!old.matches(lead))
        var late = lead
        old.acknowledgeNews(in: &late)
        #expect(late.updates.map(\.work) == [id])
        let stale = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
        #expect(stale.operation != old.operation)
        #expect(stale.news.map(\.work) == [id])
        #expect(stale.report?.text.contains("STALE") == true)
        #expect(lead.updates.first?.deliveryID == old.operation)
        old.acknowledgeNews(in: &lead)
        #expect(lead.updates == stale.news)
        var saved = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let retry = try #require(OrchestratorWake.reserve(&saved, reconcile: false, newID: UUID()))
        #expect(retry.operation == stale.operation)
        #expect(retry.report?.batch == stale.report?.batch)
        retry.acknowledgeNews(in: &saved)
        #expect(saved.updates.isEmpty)
    }

    @Test(arguments: [false, true])
    func legacyReviewKeepsOnlyACurrentReservation(moved: Bool) throws {
        var lead = try fixture()
        let reader = AgentID()
        let id = try lead.add(.init(title: "Review", brief: "Read", spaceID: space, reviews: 1), at: now)
        _ = lead.claim(id, thread: reader, branch: nil, at: now)
        lead.turnEnded(reader, text: "Approved", pullRequest: nil, at: now)
        let original = try #require(OrchestratorWake.reserve(&lead, reconcile: false, newID: UUID()))
        lead.updates[1].deliveryRevision = nil
        if moved {
            lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "def"), at: now)
        }
        var saved = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let upgraded = try #require(OrchestratorWake.reserve(&saved, reconcile: false, newID: UUID()))
        #expect(upgraded.matches(saved))
        if moved {
            #expect(upgraded.operation != original.operation)
            #expect(upgraded.news.map(\.work) == [id])
            #expect(upgraded.report?.text.contains("STALE") == true)
            #expect(saved.updates.first?.deliveryID == original.operation)
        } else {
            #expect(upgraded.operation == original.operation)
            #expect(upgraded.news == original.news)
            #expect(upgraded.report?.batch == original.report?.batch)
        }
        let replay = try #require(OrchestratorWake.reserve(&saved, reconcile: false, newID: UUID()))
        #expect(replay.operation == original.operation)
        upgraded.acknowledgeNews(in: &saved)
        original.acknowledgeNews(in: &saved)
        #expect(saved.updates.isEmpty)
    }

    @Test func legacyAcknowledgmentWithoutOperationOrChecksSurvivesRefresh() throws {
        var lead = try fixture()
        lead.updates.removeAll()
        let legacy = Data(#"{"number":1,"url":"a","merged":false}"#.utf8)
        lead.work[0].pullRequest = try JSONDecoder().decode(OrchestratorPullRequest.self, from: legacy)
        lead.work[0].reminded = true
        lead.work[0].reviewRounds = 1
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        #expect(restored[1]?.pullRequest?.head == nil)
        #expect(restored[1]?.reminderID == nil)
        let pull = OrchestratorPullRequest(number: 1, url: "a", merged: false, head: "abc",
                                           checks: .passed, availability: .open)
        restored.pullRequestSeen(worker, pull, at: now)
        #expect(restored[1]?.reminded == true)
        #expect(restored[1]?.reviewRounds == 1)
        #expect(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()) == nil)

        var next = pull
        next.head = "def"
        restored.pullRequestSeen(worker, next, at: now)
        #expect(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()) != nil)

        var replacement = pull
        replacement.number = 2
        replacement.url = "b"
        lead.pullRequestSeen(worker, replacement, at: now)
        #expect(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()) != nil)
    }

    @Test func freshnessLossPreservesAcceptedAndPendingReminderIDs() throws {
        let pull = OrchestratorPullRequest(number: 1, url: "a", merged: false, head: "abc",
                                           checks: .passed, availability: .open)
        var lead = try fixture()
        lead.updates.removeAll()
        lead.pullRequestSeen(worker, pull, at: now)
        try lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "CI", proof: .github, at: now)
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        var pending = lead
        pending.lookupUnavailable(worker)
        #expect(OrchestratorWake.reserve(&pending, reconcile: true, newID: UUID())?.operation == wake.operation)
        pending.pullRequestSeen(worker, pull, at: now)
        #expect(OrchestratorWake.reserve(&pending, reconcile: true, newID: UUID())?.operation == wake.operation)

        lead.work[0].reminded = true
        var startup = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        // SessionServer startup revokes ready marks before the first poll.
        startup.lookupUnavailable(worker)
        #expect(startup[1]?.reviewMark == nil)
        #expect(startup[1]?.pullRequest?.checks == nil)
        #expect(startup[1]?.reminderID == wake.operation)
        #expect(OrchestratorWake.reserve(&startup, reconcile: true, newID: UUID()) == nil)
        startup.lookupUnavailable(worker)
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(startup))
        restored.pullRequestSeen(worker, pull, at: now)
        #expect(restored.reviewStage(for: 1, agents: []) == .awaitingReview)
        #expect(restored[1]?.reminderID == wake.operation)
        #expect(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()) == nil)

        for head in ["abc", "new"] {
            var changed = startup
            var next = pull
            next.head = head
            if head == "abc" { next.checks = .failed }
            changed.pullRequestSeen(worker, next, at: now)
            let fresh = try #require(OrchestratorWake.reserve(&changed, reconcile: true, newID: UUID()))
            #expect(fresh.operation != wake.operation)
            changed.work[0].reminded = true
            changed.pullRequestSeen(worker, next, at: now)
            #expect(OrchestratorWake.reserve(&changed, reconcile: true, newID: UUID()) == nil)
        }
    }

    @Test func firstHeadDiscardsUnpinnedApprovalButKeepsReceipt() throws {
        var lead = try fixture()
        lead.updates.removeAll()
        let pull = OrchestratorPullRequest(number: 1, url: "a", merged: false, head: "abc",
                                           checks: .passed, availability: .open)
        lead.pullRequestSeen(worker, pull, at: now)
        try lead.markReview(1, head: "abc", action: .readyToMerge, evidence: "CI", proof: .github, at: now)
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        lead.work[0].reminded = true
        lead.work[0].pullRequest?.head = nil
        lead.pullRequestSeen(worker, pull, at: now)
        #expect(lead[1]?.reviewMark == nil)
        #expect(lead[1]?.reminderID == wake.operation)
        #expect(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()) == nil)
    }

    @Test func delayedVerdictIdentifiesTheSupersededCommit() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Reader", brief: "Read", spaceID: space, reviews: 1), at: now)
        let reader = AgentID()
        _ = lead.claim(id, thread: reader, branch: "read", at: now)
        _ = lead.started(id, thread: reader, model: nil)
        lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "def"), at: now)
        lead.turnEnded(reader, text: "Approved", pullRequest: nil, at: now)
        let report = OrchestratorText.updates(lead.updates, in: lead)
        #expect(report.text.contains("STALE") && report.text.contains("W1 at abc"))
        #expect(report.batch.reports(in: report.text).last?.body == "Approved")
        #expect(lead.reviewStage(for: 1, agents: []) == .awaitingReview)
    }

    @Test func objectiveRemindersDeduplicateAcrossRestartAndHonorStop() throws {
        var lead = OrchestratorLead()
        let oid = try lead.createObjective(title: "Fix crash", goal: "Stop startup crash", kind: .fix,
                                           blockers: ["Need patch"], nextAction: "Dispatch fix", at: now)
        let w1 = try lead.add(.init(title: "Research", brief: "Investigate", kind: .research, spaceID: space, objectiveID: oid), at: now)
        _ = lead.claim(w1, thread: worker, branch: nil, at: now)
        _ = lead.started(w1, thread: worker, model: nil)
        lead.turnEnded(worker, text: "Found nil unwrap", pullRequest: nil, at: now)
        lead.updates.removeAll()

        // Reserve reminder for the unresolved fix objective.
        let op1 = UUID()
        let wake = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: op1))
        #expect(wake.operation == op1)
        #expect(wake.reminders.isEmpty)
        #expect(wake.objectiveReminders.map(\.id) == [oid])
        let text = OrchestratorText.reminder(wake.reminders, objectives: wake.objectiveReminders, in: lead, agents: [])
        #expect(text.contains("O\(oid) [fix] Fix crash"))
        #expect(text.contains("Stop startup crash"))
        #expect(text.contains("finished research thread or closed PR does not resolve a fix objective"))

        // Across a restart before ACK, reserve reuses the exact same operation ID for deduplication.
        var restarted = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let replay = try #require(OrchestratorWake.reserve(&restarted, reconcile: true, newID: UUID()))
        #expect(replay.operation == op1)
        #expect(replay.matches(restarted))

        // After ACK (reminded = true), reserve returns nil — no uncontrolled loop.
        restarted.objectives[0].reminded = true
        #expect(OrchestratorWake.reserve(&restarted, reconcile: true, newID: UUID()) == nil)

        // Stop cancels in-flight matching and prevents any new objective reminder.
        var stopped = lead
        _ = stopped.stop(at: now)
        #expect(!wake.matches(stopped))
        #expect(stopped.objective(oid)?.reminderID == nil)
        #expect(OrchestratorWake.reserve(&stopped, reconcile: true, newID: UUID()) == nil)
    }
}
