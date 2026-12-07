import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// A Project's spend, added up from its threads' session files: each provider call counted once, under the thread (or helper)
/// that made it, whatever copies of it the files hold.
@Suite("Project usage")
struct ProjectUsageReaderTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var nowMS: Double { now.timeIntervalSince1970 * 1000 }

    private func session(_ entries: [[String: Any]]) -> Data {
        var lines = [#"{"type":"session","version":3,"id":"s","timestamp":"2027-01-15T08:00:00.000Z","cwd":"/w"}"#]
        lines += entries.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self) }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private func usage(_ input: Int, _ output: Int, cacheRead: Int = 0, cost: Double = 0) -> [String: Any] {
        ["input": input, "output": output, "cacheRead": cacheRead, "cacheWrite": 0, "totalTokens": input + output + cacheRead,
         "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": cost]]
    }

    /// One provider call: an assistant message with the usage the provider reported, `minutesAgo` before `now`.
    private func call(_ id: String, model: String, _ spent: [String: Any], minutesAgo: Double = 5) -> [String: Any] {
        ["type": "message", "id": id, "parentId": NSNull(), "timestamp": "2027-01-15T08:00:00.000Z",
         "message": ["role": "assistant", "content": [["type": "text", "text": "ok"]], "provider": "anthropic", "model": model,
                     "usage": spent, "stopReason": "stop", "timestamp": nowMS - minutesAgo * 60_000]]
    }

    private func user(_ id: String) -> [String: Any] {
        ["type": "message", "id": id, "parentId": NSNull(), "timestamp": "2027-01-15T08:00:00.000Z",
         "message": ["role": "user", "content": "go", "timestamp": nowMS - 600_000]]
    }

    private func helperStarted(_ id: String, name: String) -> [String: Any] {
        ["type": "custom", "customType": "shepherd-child", "id": "c-\(id)", "parentId": NSNull(), "timestamp": "2027-01-15T08:00:00.000Z",
         "data": ["id": id, "owner": "s", "role": "worker", "name": name, "task": "audit tests"]]
    }

    private func thread(_ id: String, role: ProjectUsage.Thread.Role = .task, title: String, unavailable: Bool = false,
                        sessions: [Data], helpers: [ProjectUsageReader.Helper] = []) -> ProjectUsageReader.Thread {
        .init(usage: .init(id: AgentID(rawValue: id), role: role, taskID: role == .task ? ProjectTaskID(rawValue: "task-\(id)") : nil,
                           title: title, unavailable: unavailable),
              sessions: sessions, helpers: helpers)
    }

    @Test func spendIsSplitByThreadHelperAndModelAndEachCallCountsOnce() throws {
        let coordinator = session([user("u0"), call("a0", model: "claude-opus", usage(1_000, 200, cost: 0.10))])
        // The worker: a call before a Shepherd restart, a pi retry of a failed call (two calls, both spent), a follow-up after the
        // resume, cache warming and a compaction. Its helpers' starts are in the same file.
        let workerEntries: [[String: Any]] = [
            user("u1"),
            call("w1", model: "claude-sonnet", usage(2_000, 100, cacheRead: 5_000), minutesAgo: 120),
            helperStarted("native-fork", name: "test-audit"),
            helperStarted("native-fresh", name: "scout"),
            call("w2", model: "claude-sonnet", usage(3_000, 0), minutesAgo: 30),
            call("w3", model: "claude-sonnet", usage(3_000, 400), minutesAgo: 29),
            user("u2"),
            call("w4", model: "claude-sonnet", usage(1_000, 50)),
            ["type": "usage", "id": "k1", "parentId": NSNull(), "timestamp": "2027-01-15T07:59:00.000Z", "kind": "cache_warm",
             "provider": "anthropic", "model": "claude-sonnet", "usage": usage(0, 1, cacheRead: 9_000)],
            ["type": "compaction", "id": "k2", "parentId": NSNull(), "timestamp": "2027-01-15T07:58:00.000Z", "summary": "…",
             "firstKeptEntryId": "w4", "tokensBefore": 1, "usage": usage(4_000, 300)],
        ]
        let worker = session(workerEntries)
        // A forked helper starts with a copy of the worker's conversation (the same calls, new entry ids), then works on its own.
        let forked = session([user("f0"), call("x1", model: "claude-sonnet", usage(2_000, 100, cacheRead: 5_000), minutesAgo: 120),
                              call("x2", model: "claude-sonnet", usage(3_000, 0), minutesAgo: 30),
                              call("f1", model: "claude-haiku", usage(700_000, 6_000, cost: 1.5), minutesAgo: 10),
                              call("f2", model: "claude-haiku", usage(800_000, 7_000, cost: 1.7), minutesAgo: 90)])
        let fresh = session([call("h1", model: "claude-haiku", usage(10, 5))])
        let helpers = ProjectUsageReader.helpers(worker).map { helper in
            ProjectUsageReader.Helper(id: helper.id, name: helper.name, session: helper.id == "native-fork" ? forked : fresh)
        }
        #expect(helpers.map(\.name) == ["test-audit", "scout"])

        // The worker's file was left in two folders when its thread moved; a remote task's records are not on this owner.
        let result = ProjectUsageReader.usage([
            thread("coord", role: .coordinator, title: "Coordinator", sessions: [coordinator]),
            thread("worker", title: "Audit tests", sessions: [worker, worker], helpers: helpers),
            thread("remote", title: "Elsewhere", unavailable: true, sessions: [worker]),
        ], now: now)

        let workerOwn = (2_000 + 100 + 5_000) + 3_000 + 3_400 + 1_050 + 9_001 + 4_300
        let forkOwn = 706_000 + 807_000
        let workerRow = try #require(result.threads.first { $0.id.rawValue == "worker" })
        #expect(workerRow.helpers.map(\.name) == ["test-audit", "scout"])
        #expect(workerRow.helpers.map(\.tokens.total) == [forkOwn, 15])
        #expect(workerRow.tokens.total == workerOwn + forkOwn + 15)
        #expect(abs(workerRow.tokens.cost - 3.2) < 0.0001)
        // Calls in the last hour: the retry pair, the follow-up, cache warming, the compaction, and the helpers' recent ones.
        #expect(workerRow.lastHour.total == 3_000 + 3_400 + 1_050 + 9_001 + 4_300 + 706_000 + 15)
        // pi records no model for a compaction summary.
        #expect(workerRow.models.map(\.model) == ["anthropic/claude-haiku", "anthropic/claude-sonnet", "summaries"])

        let coordinatorRow = try #require(result.threads.first { $0.role == .coordinator })
        #expect(coordinatorRow.tokens.total == 1_200)
        let remote = try #require(result.threads.first { $0.id.rawValue == "remote" })
        #expect(remote.unavailable && remote.tokens.total == 0)

        // The Project's total is the threads' sum, largest first, and each thread's share comes from it.
        #expect(result.tokens.total == workerOwn + forkOwn + 15 + 1_200)
        #expect(result.threads.map(\.id.rawValue) == ["worker", "coord", "remote"])
        #expect(result.models.reduce(0) { $0 + $1.tokens.total } == result.tokens.total)
        #expect(result.models.first?.model == "anthropic/claude-haiku")
        #expect(abs(result.share(workerRow) + result.share(coordinatorRow) - 1) < 0.0001)
    }

    @Test func aHelperIDIsAFolderNameNeverAPath() {
        let data = session([helperStarted("native-ok_1", name: "a"), helperStarted("../../etc", name: "b"),
                            helperStarted("native-ok_1", name: "again"), helperStarted("native-x/../y", name: "c")])
        #expect(ProjectUsageReader.helpers(data).map(\.id) == ["native-ok_1"])
    }
}
