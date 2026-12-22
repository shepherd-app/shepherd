import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

struct ClaudeHarnessTests {
    @Test func modelNamesAreScopedToTheirHarness() {
        let id = "anthropic/claude-opus-5-6"
        var listing = ModelListing(models: [id], defaultModel: id, names: [id: "Other name"])
        listing.add(ModelListing(models: [id], defaultModel: id, names: [id: "Opus 5.6"]), of: .claude)
        #expect(listing.names == [id: "Other name", "claude:" + id: "Opus 5.6"])
    }

    @Test func noFallbackToPersonalCLIOrPiProvider() throws {
        let root = try makeScratchDirectory("missing-claude")
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ClaudeHarness(support: root)
        #expect(harness.models().models.isEmpty)
        let row = try #require(AgentHarnesses.rows([harness], switched: ["claude": true]).first { $0.id == "claude" })
        #expect(row.installed == false && !row.on && row.note == "Not installed")
        let old = Data(#"{"id":"pi","name":"Pi","note":"Built in","on":true}"#.utf8)
        #expect(try JSONDecoder().decode(HostSettings.Harness.self, from: old).installed == nil)
        #expect(harness.id.qualified("anthropic/sonnet") == "claude:anthropic/sonnet")
        #expect(AgentEngine.parse("anthropic/sonnet").engine == .pi)
        #expect(throws: AgentStartFailure.self) { try harness.check(model: "other/sonnet") }
        let agent = Agent(name: "Review", spaceID: SpaceID(), tabID: TabID())
        let launch = AgentHarnessLaunch(model: "anthropic/sonnet", thinking: .medium, userHome: root.path, socketPath: "fixture", instructionsDirectory: root)
        #expect(throws: AgentStartFailure.self) { try harness.command(for: agent, cwd: root.path, launch: launch) }
        #expect(harness.transcript(sessionID: "../other", cwd: root.path) == nil)
    }

    @Test func portableHistorySurvivesAChangeOfWorkspaceAndHarness() throws {
        let root = try makeScratchDirectory("claude-handoff")
        defer { try? FileManager.default.removeItem(at: root) }
        let harness = ClaudeHarness(support: root)
        let folder = root.appendingPathComponent("ClaudeCode/threads/thread-a")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let seed = root.appendingPathComponent("from-pi.json")
        let question = #"{"role":"user","timestamp":100,"content":[{"type":"text","text":"Which date?"}]}"#
        let answer = #"{"role":"assistant","timestamp":200,"content":[{"type":"text","text":"Friday."}]}"#
        try Data("{\"messages\":[\(question),\(answer)]}".utf8).write(to: seed)
        let args = ["--session", folder.appendingPathComponent("messages.jsonl").path, "--model", "sonnet", "--seed-history", seed.path]
        _ = try ClaudeAdapter(args)
        _ = try ClaudeAdapter(args)
        let file = try #require(harness.transcript(sessionID: "thread-a", cwd: "/new-workspace"))
        let snapshot = try #require(KestrelSessionFile.preview(transcript: file, sessionID: "thread-a", model: "anthropic/sonnet", thinking: nil, originStore: nil))
        #expect(snapshot.messages.map(\.role) == ["user", "assistant"])
        #expect(snapshot.messages.last?.blocks.last?.text == "Friday.")
        let copy = KestrelSessionFile.transcriptSnapshot(transcript: file, sessionID: "thread-a", beforeEntryID: nil)
        guard case .snapshot(let page) = copy else { Issue.record("Copy Transcript failed"); return }
        #expect(page.messages.count == 2)
        #expect(KestrelSessionFile.transcriptText(file: file) == "user: Which date?\n\nassistant: Friday.")
        let sessions = root.appendingPathComponent("pi/sessions")
        let forked = try harness.fork(sessionID: "thread-a", cwd: root.path, sessionsRoot: sessions)
        let child = try #require(forked)
        #expect(child != "thread-a")
        let imported = try #require(PiSessionFile.file(sessionID: child, cwd: root.path, sessionsRoot: sessions))
        #expect(PiSessionFile.transcript(file: imported)?.contains("Friday.") == true)
        let back = try #require(HarnessHistory.seed(transcript: file))
        let saved = try JSONSerialization.jsonObject(with: back) as? [String: Any]
        #expect((saved?["messages"] as? [Any])?.count == 2)
    }

    @Test func subscriptionObservationsAreSeparateFromKeysAndOldLogins() throws {
        let root = try makeScratchDirectory("claude-usage")
        defer { try? FileManager.default.removeItem(at: root) }
        let generation = try ClaudeUsage.generation(home: root)
        var env = ["HOME": root.path, "SHEPHERD_CLAUDE_USAGE": generation.uuidString]
        func record(_ type: String, _ fraction: Any, _ time: Double, _ reset: Double) {
            let info: [String: Any] = ["rateLimitType": type, "utilization": fraction, "resetsAt": reset, "status": "allowed"]
            ClaudeUsage.observe(["type": "rate_limit_event", "rate_limit_info": info], environment: env, now: time)
        }
        record("five_hour", 0.25, 110, 200)
        record("five_hour", 0.02, 100, 200)
        record("seven_day", 0.5, 120, 500)
        record("seven_day_sonnet", true, 125, 500)
        record("unknown", 0.2, 130, 500)
        env["ANTHROPIC_API_KEY"] = "fixture"
        record("seven_day", 1, 135, 500)
        let windows = ClaudeUsage.current(home: root, now: 140).map(\.window)
        #expect(windows.map(\.name) == ["5-hour", "Week"])
        #expect(windows.map(\.usedPercent) == [25, 50])
        #expect(ClaudeUsage.current(home: root, now: 200).map(\.window.name) == ["Week"])
        env["ANTHROPIC_API_KEY"] = nil
        try ClaudeUsage.clear(home: root)
        record("seven_day", 0.5, 150, 500)
        #expect(ClaudeUsage.current(home: root, now: 160).isEmpty)
    }

    /// Claude Code's `get_usage` answer, the shape 2.1.354 returned for a Max plan: percentages
    /// and ISO dates, unknown keys and empty windows alongside.
    @Test func planLimitsFromGetUsage() throws {
        let root = try makeScratchDirectory("claude-get-usage")
        defer { try? FileManager.default.removeItem(at: root) }
        let generation = try ClaudeUsage.generation(home: root)
        let now = try #require(ISO8601DateFormatter().date(from: "2026-12-22T00:00:00Z")).timeIntervalSince1970
        let limits: [String: Any] = [
            "five_hour": NSNull(),
            "seven_day": ["utilization": 7, "resets_at": "2026-12-22T22:00:00+00:00"],
            "seven_day_opus": ["utilization": 40.5, "resets_at": "2026-12-23T01:00:00.123Z"],
            "seven_day_sonnet": ["utilization": 150, "resets_at": "2026-12-23T01:00:00Z"],
            "nimbus_quill": ["utilization": 3, "resets_at": "2026-12-23T01:00:00Z"],
            "extra_usage": ["utilization": 0, "resets_at": NSNull()],
        ]
        ClaudeUsage.record(limits, home: root, generation: generation, now: now)
        let windows = ClaudeUsage.current(home: root, now: now + 1).map(\.window)
        #expect(windows.map(\.name) == ["Week", "Opus week"])
        #expect(windows.map(\.usedPercent) == [7, 40.5])
        // A reading for a login that has since signed out is dropped.
        try ClaudeUsage.clear(home: root)
        ClaudeUsage.record(limits, home: root, generation: generation, now: now)
        #expect(ClaudeUsage.current(home: root, now: now + 1).isEmpty)
    }
}
