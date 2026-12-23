import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// The Usage page asks a host for what its threads spent: the host reads each harness's own files (pi's session files, a Kestrel
/// transcript, Muse Code's runtime log) and its helpers', prices each call once, and answers a client over the remote protocol.
/// A price the person sets is kept on the host and applies to past use.
@Suite("Usage dashboard", .integrationTimeLimit)
struct UsageDashboardTests {
    private func line(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private func message(provider: String, model: String, input: Int, output: Int, cacheRead: Int = 0, cost: Double, at ms: Double) -> [String: Any] {
        ["role": "assistant", "provider": provider, "model": model, "timestamp": ms, "content": [],
         "usage": ["input": input, "output": output, "cacheRead": cacheRead, "cacheWrite": 0, "cost": ["total": cost]]]
    }

    @Test func everyHarnessesThreadsAndHelpersAreCountedAndPricedOnce() async throws {
        let remote = try RemoteHost()
        defer { remote.stop() }
        let server = remote.server
        let scratch = remote.host.dir
        let space = Fixture.space("acme-web", path: scratch.appendingPathComponent("acme-web").path)
        try FileManager.default.createDirectory(atPath: space.path, withIntermediateDirectories: true)
        var pi = Fixture.agent(in: space, name: "Pi thread")
        pi.agent.piSessionID = "usage-pi-\(UUID().uuidString)"
        var kestrel = Fixture.agent(in: space, name: "Kestrel thread")
        kestrel.agent.engine = .kestrel
        kestrel.agent.piSessionID = "usage-k-\(UUID().uuidString)"
        var muse = Fixture.agent(in: space, name: "Muse thread")
        muse.agent.engine = .muse
        muse.agent.piSessionID = "usage-m-\(UUID().uuidString)"
        try await remote.host.seed(Fixture.workspace([pi, kestrel, muse], space: space))

        let kestrelHome = scratch.appendingPathComponent("kestrel-home", isDirectory: true)
        await server.enqueueValue { server.harnesses[.kestrel] = KestrelHarness(KestrelEngine(command: [], home: kestrelHome)) }
        server.usageListPrices = { ["openai-codex/gpt-6": UsagePrice(input: 2, output: 8, cacheRead: 0.5),
                                    "anthropic/claude-sonnet-5": UsagePrice(input: 3, output: 15, cacheRead: 0.3)] }

        let now = Date().timeIntervalSince1970 * 1000
        // Pi: its session file, and a helper whose folder names the thread's session.
        let folder = server.pi.sessionsRoot.appendingPathComponent("--usage-\(UUID().uuidString)--", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let piCall = message(provider: "anthropic", model: "claude-sonnet-5", input: 1_000, output: 100, cacheRead: 9_000, cost: 0.25, at: now - 60_000)
        try ([try line(["type": "session", "id": pi.agent.piSessionID!]), try line(["type": "message", "id": "m1", "message": piCall]),
              try line(["type": "compaction", "timestamp": ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: (now - 5_000) / 1000)),
                        "usage": ["input": 500, "output": 50, "cost": ["total": 0.01]]])]
            .joined(separator: "\n") + "\n").write(to: folder.appendingPathComponent("2027_\(pi.agent.piSessionID!).jsonl"), atomically: true, encoding: .utf8)
        let helper = URL(fileURLWithPath: remote.host.server.socketPath).deletingLastPathComponent()
            .appendingPathComponent("children/native-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: helper, withIntermediateDirectories: true)
        try line(["owner": pi.agent.piSessionID!, "model": "anthropic/claude-sonnet-5"]).write(to: helper.appendingPathComponent("status.json"), atomically: true, encoding: .utf8)
        // The helper forked its thread's conversation: the thread's call again, then its own.
        try ([try line(["type": "message", "id": "m1", "message": piCall]),
              try line(["type": "message", "id": "h1", "message": message(provider: "anthropic", model: "claude-sonnet-5", input: 2_000, output: 0, cost: 0.5, at: now - 30_000)])]
            .joined(separator: "\n") + "\n").write(to: helper.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)

        // Kestrel: its transcript beside its session, priced at zero by the harness, so Shepherd estimates it.
        let transcript = KestrelSessionFile.transcript(beside: KestrelSessionFile.sessionURL(sessionID: kestrel.agent.piSessionID!, cwd: AgentLaunch.resolvedCwd(space.path), home: kestrelHome))
        try FileManager.default.createDirectory(at: transcript.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (try line(message(provider: "openai-codex", model: "gpt-6", input: 1_000_000, output: 0, cost: 0, at: now - 20_000)) + "\n")
            .write(to: transcript, atomically: true, encoding: .utf8)

        // Muse Code: the thread's binding names Muse's own session, whose runtime log holds the calls. No price: unpriced.
        let museHome = try #require(server.harnesses[.muse] as? MuseHarness).home
        let museSessions = museHome.appendingPathComponent("sessions", isDirectory: true)
        let native = "msp-\(UUID().uuidString)"
        let logFolder = museSessions.appendingPathComponent("runtime/\(native)", isDirectory: true)
        try FileManager.default.createDirectory(at: logFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logFolder) }
        try line(["sessionId": native]).write(to: museSessions.appendingPathComponent("\(muse.agent.piSessionID!).msp.json"), atomically: true, encoding: .utf8)
        try (try line(["record_type": "event", "payload_type": "runtime.session", "id": "r-\(native)", "recorded_at": (now - 10_000) * 1000,
                       "stream": ["id": native],
                       "payload": ["event": ["kind": "model_completed", "model": "muse-code",
                                             "usage": ["input_tokens": 4_000, "output_tokens": 100, "cached_input_tokens": 3_000]]]]) + "\n")
            .write(to: logFolder.appendingPathComponent("session.jsonl"), atomically: true, encoding: .utf8)

        let client = try await remote.typed()
        defer { client.disconnect() }
        #expect(client.supports(.usageDashboard))
        guard case .dashboard(let read) = try await client.usage(.dashboard(UsageDashboardQuery(period: .week))) else {
            Issue.record("not a dashboard"); return
        }
        let byHarness = Dictionary(uniqueKeysWithValues: read.harnesses.map { ($0.harness, $0) })
        #expect(byHarness["pi"]?.threads == 1)
        #expect(byHarness["pi"]?.amount.tokens == 10_100 + 550 + 2_000)
        #expect(abs((byHarness["pi"]?.amount.reported ?? 0) - 0.76) < 1e-9, "the forked copy of the thread's call is counted once")
        #expect(read.models.contains { $0.model == UsageDashboard.summariesModel && $0.harness == "pi" })
        #expect(byHarness["kestrel"]?.amount.estimated == 2)
        #expect(byHarness["kestrel"]?.amount.reported == 0)
        #expect(byHarness["muse"]?.amount.unpricedTokens == 4_100)
        #expect(byHarness["muse"]?.amount.cacheRead == 3_000)
        #expect(read.spaces.allSatisfy { $0.name == "acme-web" })
        #expect(read.models.contains { $0.model == "meta/muse-code" && $0.harness == "muse" })
        #expect(read.buckets.count == 7)

        // A price for Muse Code: kept on the host, and past use is estimated with it.
        guard case .prices(let prices) = try await client.usage(.setPrice(model: "meta/muse-code", price: UsagePrice(input: 1, output: 10))) else {
            Issue.record("not prices"); return
        }
        #expect(prices["meta/muse-code"] == UsagePrice(input: 1, output: 10))
        #expect(UsagePriceStore(url: server.usagePrices.url).prices() == prices)
        guard case .dashboard(let priced) = try await client.usage(.dashboard(UsageDashboardQuery(period: .week))) else { return }
        let musePriced = try #require(priced.harnesses.first { $0.harness == "muse" })
        #expect(abs(musePriced.amount.estimated - (4_000.0 * 1 + 100.0 * 10) / 1_000_000) < 1e-12)
        #expect(musePriced.amount.unpricedTokens == 0)
        #expect(priced.prices["meta/muse-code"] != nil)

        // Cleared, and a price that isn't one is refused.
        _ = try await client.usage(.setPrice(model: "meta/muse-code", price: nil))
        #expect(server.usagePrices.prices().isEmpty)
        await #expect(throws: RemoteHostClientError.self) {
            _ = try await client.usage(.setPrice(model: "meta/muse-code", price: UsagePrice(input: -1, output: 0)))
        }
    }

    @Test func anOlderHostIsRefusedBeforeAnythingIsSent() async throws {
        let remote = try RemoteHost()
        defer { remote.stop() }
        remote.server.advertisedCapabilities.removeAll { $0 == RemoteProtocol.usageDashboardCapability }
        let client = try await remote.typed()
        defer { client.disconnect() }
        #expect(!client.supports(.usageDashboard))
        do {
            _ = try await client.usage(.dashboard(UsageDashboardQuery(period: .day)))
            Issue.record("an older host answered")
        } catch RemoteHostClientError.rejected(let code, _) { #expect(code == "update_required") }
    }
}
