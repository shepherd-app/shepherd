import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions

/// The Usage page's sums on one host: each harness's records read from its own files, priced once (reported, estimated or
/// unpriced), and split into the client's hours or days.
@Suite("Usage dashboard reader")
struct UsageDashboardReaderTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var nowMS: Double { now.timeIntervalSince1970 * 1000 }
    private let utc = UsageDashboardQuery(period: .week, timeZone: "UTC", secondsFromGMT: 0)

    private func lines(_ objects: [[String: Any]]) -> Data {
        Data((objects.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self) }
            .joined(separator: "\n") + "\n").utf8)
    }

    private func message(model: String, provider: String, input: Int, output: Int, cacheRead: Int = 0, cost: Double, at: Double) -> [String: Any] {
        ["role": "assistant", "content": [["type": "text", "text": "ok"]], "provider": provider, "model": model, "api": "openai-responses",
         "stopReason": "stop", "timestamp": at,
         "usage": ["input": input, "output": output, "cacheRead": cacheRead, "cacheWrite": 0, "totalTokens": input + output + cacheRead,
                   "cost": ["input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "total": cost]]]
    }

    private func museEvent(id: String, stream: String, model: Any, input: Int, output: Int, cached: Int, at: Double,
                           kind: String = "model_completed", runRecord: String? = nil) -> [String: Any] {
        var payload: [String: Any] = ["event": ["kind": kind, "model": model,
                                                "usage": ["input_tokens": input, "output_tokens": output, "cached_input_tokens": cached,
                                                          "reasoning_tokens": 3]]]
        payload["source_run_record_id"] = runRecord
        return ["record_type": "event", "payload_type": "runtime.session", "id": id, "recorded_at": at * 1000,
                "stream": ["id": stream], "payload": payload]
    }

    @Test func aKestrelTranscriptsMessagesAreItsCallsUnderTheirProvidersModel() {
        let data = lines([
            ["role": "user", "content": "go", "timestamp": nowMS - 60_000],
            message(model: "gpt-6.3-astra", provider: "openai-codex", input: 25_579, output: 14, cost: 0, at: nowMS - 50_000),
            message(model: "gpt-6.3-astra", provider: "openai-codex", input: 796, output: 22, cacheRead: 4_000, cost: 0.02, at: nowMS - 40_000),
        ])
        let records = ProjectUsageReader.records(data, format: .transcript)
        #expect(records.map(\.model) == ["openai-codex/gpt-6.3-astra", "openai-codex/gpt-6.3-astra"])
        #expect(records.map(\.tokens.total) == [25_593, 4_818])
        #expect(records.last?.tokens.cost == 0.02)
        #expect(records.first?.at == nowMS - 50_000)
    }

    @Test func museLogsCountEachModelCallOnceWithCacheTakenOutOfInput() {
        let data = lines([
            museEvent(id: "r1", stream: "m-1", model: "muse-code", input: 1_000, output: 50, cached: 800, at: nowMS - 30_000),
            // Two events of one run record are one call: the same key.
            museEvent(id: "r1-copy", stream: "m-1", model: "muse-code", input: 1_000, output: 50, cached: 800, at: nowMS - 30_000,
                      runRecord: "run-1"),
            museEvent(id: "r2", stream: "m-1", model: ["model_id": "muse-code"], input: 200, output: 10, cached: 0, at: nowMS - 20_000,
                      kind: "automated_review_completed", runRecord: "run-1"),
            museEvent(id: "r3", stream: "m-2", model: "meta/muse-lite", input: 10, output: 1, cached: 0, at: nowMS - 10_000, kind: "tool_started"),
            ["record_type": "event", "payload_type": "runtime.session", "id": "r4", "payload": ["event": ["kind": "turn_started"]]],
        ])
        let records = ProjectUsageReader.records(data, format: .muse)
        #expect(records.count == 3)
        #expect(records[0].model == "meta/muse-code")
        #expect(records[0].tokens.input == 200)
        #expect(records[0].tokens.cacheRead == 800)
        #expect(records[0].tokens.output == 50)
        #expect(records[0].stream == "m-1")
        #expect(records[0].at == nowMS - 30_000)
        #expect(records[1].key == records[2].key)
        #expect(records.allSatisfy { $0.tokens.cost == 0 })
    }

    @Test func eachRecordIsReportedEstimatedOrUnpricedAndAPersonsPriceComesFirst() {
        func record(_ model: String, input: Int, output: Int, cacheRead: Int = 0, cost: Double = 0) -> ProjectUsageReader.Record {
            .init(key: UUID().uuidString, model: model, tokens: .init(input: input, output: output, cacheRead: cacheRead, cost: cost), at: nowMS)
        }
        let list = ["anthropic/claude-sonnet-5": UsagePrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75),
                    "ollama/qwen3-coder": UsagePrice(input: 0, output: 0, cacheRead: 0, cacheWrite: 0)]
        let reported = UsageDashboardReader.price(record("anthropic/claude-sonnet-5", input: 1_000, output: 100, cacheRead: 1_000_000, cost: 0.5),
                                                  listPrices: list, prices: [:])
        #expect(reported.reported == 0.5)
        #expect(reported.estimated == 0)
        #expect(abs(reported.saved - 2.7) < 1e-9)

        let estimated = UsageDashboardReader.price(record("anthropic/claude-sonnet-5", input: 1_000_000, output: 1_000_000), listPrices: list, prices: [:])
        #expect(estimated.reported == 0)
        #expect(estimated.estimated == 18)

        // An all-zero list price is no price: the tokens count, the cost doesn't.
        let unpriced = UsageDashboardReader.price(record("ollama/qwen3-coder", input: 7, output: 3), listPrices: list, prices: [:])
        #expect(unpriced.cost == 0)
        #expect(unpriced.unpricedTokens == 10)

        let set = UsageDashboardReader.price(record("ollama/qwen3-coder", input: 2_000_000, output: 1_000_000), listPrices: list,
                                             prices: ["ollama/qwen3-coder": UsagePrice(input: 0.4, output: 1.6)])
        #expect(abs(set.estimated - 2.4) < 1e-9)
        #expect(set.unpricedTokens == 0)
    }

    @Test func dailyBucketsFollowTheClientsZoneAndHourlyOnesTheLast24Hours() {
        let lisbon = UsageDashboardQuery(period: .week, timeZone: "Asia/Tokyo", secondsFromGMT: 32_400)
        let starts = UsageDashboardReader.bucketStarts(lisbon, now: now)
        #expect(starts.count == 7)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        #expect(starts.last == calendar.startOfDay(for: now).timeIntervalSince1970 * 1000)
        #expect(starts.allSatisfy { calendar.component(.hour, from: Date(timeIntervalSince1970: $0 / 1000)) == 0 })

        let hours = UsageDashboardReader.bucketStarts(UsageDashboardQuery(period: .day, timeZone: "UTC", secondsFromGMT: 0), now: now)
        #expect(hours.count == 24)
        #expect(hours.last! <= nowMS && nowMS - hours.last! < 3_600_000)
        #expect(hours[1] - hours[0] == 3_600_000)
        #expect(UsageDashboardReader.bucket(hours[0] - 1, hours) == nil)
        #expect(UsageDashboardReader.bucket(hours[3] + 10, hours) == 3)
        #expect(UsageDashboardReader.bucket(nowMS + 10_000, hours) == 23)
    }

    @Test func aHostsSumsSplitByHarnessModelAndSpaceCountingEachCallOnce() {
        let price = ["anthropic/claude-sonnet-5": UsagePrice(input: 3, output: 15, cacheRead: 0.3)]
        let call = ProjectUsageReader.Record(key: "a", model: "anthropic/claude-sonnet-5",
                                             tokens: .init(input: 100, output: 10, cacheRead: 900, cost: 0.4), at: nowMS - 3_600_000)
        let old = ProjectUsageReader.Record(key: "old", model: "anthropic/claude-sonnet-5",
                                            tokens: .init(input: 100, output: 10, cost: 9), at: nowMS - 30 * 86_400_000)
        let muse = ProjectUsageReader.Record(key: "muse|1", model: "meta/muse-code", tokens: .init(input: 1_000_000, output: 0), at: nowMS - 2 * 86_400_000)
        let summary = ProjectUsageReader.Record(key: "s", model: "summaries", tokens: .init(input: 50, output: 5, cost: 0.01), at: nowMS - 60_000)
        let threads: [UsageDashboardReader.Thread] = [
            .init(id: "t1", harness: "pi", space: "acme-web", records: [[call, old, summary], [call]]),
            // A helper forked from t1 carries t1's call again: counted once.
            .init(id: "t2", harness: "pi", space: "acme-web", records: [[call]]),
            .init(id: "t3", harness: "muse", space: nil, records: [[muse]]),
            .init(id: "t4", harness: "kestrel", space: "docs-site", records: [[old]]),
        ]
        let dashboard = UsageDashboardReader.dashboard(threads, query: utc, now: now, listPrices: price,
                                                       prices: ["meta/muse-code": UsagePrice(input: 1, output: 4)])
        #expect(dashboard.buckets.count == 7)
        #expect(dashboard.harnesses.map(\.harness) == ["muse", "pi"])
        let pi = dashboard.harnesses.first { $0.harness == "pi" }!
        #expect(pi.threads == 1)
        #expect(abs(pi.amount.reported - 0.41) < 1e-9)
        #expect(pi.amount.tokens == 1_010 + 55)
        let museRow = dashboard.harnesses.first { $0.harness == "muse" }!
        #expect(museRow.amount.estimated == 1)
        #expect(Set(dashboard.models.map(\.model)) == ["anthropic/claude-sonnet-5", "summaries", "meta/muse-code"])
        #expect(dashboard.spaces.contains { $0.name == nil && $0.harness == "muse" && $0.threads == 1 })
        #expect(dashboard.spaces.contains { $0.name == "acme-web" && $0.threads == 1 })
        #expect(dashboard.buckets.flatMap(\.parts).reduce(0) { $0 + $1.amount.cost } == dashboard.harnesses.reduce(0) { $0 + $1.amount.cost })
        #expect(dashboard.prices["meta/muse-code"] == UsagePrice(input: 1, output: 4))
    }

    @Test func pricesSetOnTheHostAreKeptAndCleared() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("usage-prices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = UsagePriceStore(url: url)
        #expect(store.prices().isEmpty)
        try store.set(UsagePrice(input: 0.4, output: 1.6), for: "ollama/qwen3-coder")
        #expect(UsagePriceStore(url: url).prices() == ["ollama/qwen3-coder": UsagePrice(input: 0.4, output: 1.6)])
        try store.set(nil, for: "ollama/qwen3-coder")
        #expect(UsagePriceStore(url: url).prices().isEmpty)
        try Data("{broken".utf8).write(to: url)
        #expect(store.prices().isEmpty)
    }

    @Test func piCatalogEntriesCarryTheirListPrice() {
        let output = #"{"type":"response","id":"shepherd-models","command":"get_available_models","success":true,"data":{"models":[{"provider":"anthropic","id":"claude-sonnet-5","reasoning":true,"cost":{"input":3,"output":15,"cacheRead":0.3,"cacheWrite":3.75}},{"provider":"ollama","id":"qwen3-coder","reasoning":false}]}}"#
        let entries = PiModelCatalog.parseEntries(output)
        #expect(entries.first?.price == UsagePrice(input: 3, output: 15, cacheRead: 0.3, cacheWrite: 3.75))
        #expect(entries.last?.price == nil)
    }
}
