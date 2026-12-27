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

    @Test func durableOperationsNeverAbsorbNewerNewsOrRevisions() throws {
        var lead = try fixture()
        let news = try #require(OrchestratorWake.reserve(&lead, reconcile: true, newID: UUID()))
        #expect(news.reminders.isEmpty)
        let other = AgentID()
        try lead.add(.init(title: "B", brief: "Make", spaceID: space), at: now)
        _ = lead.claim(2, thread: other, branch: "b", at: now)
        lead.turnFailed(other, "Failed", at: now)
        var restored = try JSONDecoder().decode(OrchestratorLead.self, from: JSONEncoder().encode(lead))
        let replay = try #require(OrchestratorWake.reserve(&restored, reconcile: true, newID: UUID()))
        #expect(replay.operation == news.operation)
        #expect(replay.news == news.news)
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

    @Test func retirementRechecksActivityAndExactSettledAttempt() throws {
        var lead = try fixture()
        try lead.settle(1, .stopped, note: "closed", at: now)
        var agent = Agent(id: worker, name: "A", spaceID: space, tabID: TabID())
        let fence = OrchestratorRetirement(owner: AgentID(), work: try #require(lead[1]), agent: agent)
        #expect(fence.matches(agent, lead: lead))
        for status in [AgentStatus.working, .blocked] {
            agent.status = status
            #expect(!fence.matches(agent, lead: lead))
        }
        agent.status = .done
        try lead.resumed(1, at: now.addingTimeInterval(1))
        #expect(!fence.matches(agent, lead: lead))
        try lead.settle(1, .stopped, note: "closed", at: now.addingTimeInterval(2))
        #expect(!fence.matches(agent, lead: lead))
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

    @Test func delayedVerdictIdentifiesTheSupersededCommit() throws {
        var lead = try fixture()
        let id = try lead.add(.init(title: "Reader", brief: "Read", spaceID: space, reviews: 1), at: now)
        let reader = AgentID()
        _ = lead.claim(id, thread: reader, branch: "read", at: now)
        _ = lead.started(id, thread: reader, model: nil)
        lead.pullRequestSeen(worker, .init(number: 1, url: "a", merged: false, head: "def"), at: now)
        lead.turnEnded(reader, text: "Approved", pullRequest: nil, at: now)
        let report = OrchestratorText.updates(lead.updates, in: lead)
        #expect(report.contains("STALE") && report.contains("W1 at abc"))
        #expect(lead.reviewStage(for: 1, agents: []) == .awaitingReview)
    }
}
