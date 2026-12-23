import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdRemote

/// The Usage page's words and shapes from every Mac's answer: answers added up by bucket, harness, model and space; dollars,
/// tokens and ≈ as the board writes them; Set price where a model has none; limits from the account a harness uses.
@Suite("Usage presentation")
struct UsagePresentationTests {
    private let day = 86_400_000.0

    private func dashboard(_ start: Double, pi: UsageAmount, muse: UsageAmount = .init(), threads: Int = 2) -> UsageDashboard {
        UsageDashboard(
            period: .week, measuredAt: start + 6 * day,
            buckets: (0..<7).map { .init(start: start + Double($0) * day, parts: $0 == 6 ? [.init(harness: "pi", amount: pi), .init(harness: "muse", amount: muse)] : []) },
            harnesses: [.init(harness: "pi", threads: threads, amount: pi)] + (muse.tokens > 0 ? [.init(harness: "muse", threads: 1, amount: muse)] : []),
            models: [.init(model: "anthropic/claude-sonnet-5", harness: "pi", amount: pi)]
                + (muse.tokens > 0 ? [.init(model: "meta/muse-code", harness: "muse", amount: muse)] : []),
            spaces: [.init(name: "acme-web", harness: "pi", threads: threads, amount: pi)]
                + (muse.tokens > 0 ? [.init(name: nil, harness: "muse", threads: 1, amount: muse)] : []))
    }

    @Test func twoMacsAnswersAddUpByBucketHarnessModelAndSpace() throws {
        let start = 1_800_000_000_000.0
        let a = dashboard(start, pi: UsageAmount(input: 100, output: 10, cacheRead: 900, reported: 2))
        var b = dashboard(start + day, pi: UsageAmount(input: 50, output: 5, reported: 1), threads: 1)
        b.prices = ["ollama/qwen3-coder": UsagePrice(input: 0.4, output: 1.6)]
        let merged = try #require(UsageMerge.merge([a, b]))
        #expect(merged.buckets.count == 7, "the newest buckets of the period")
        #expect(merged.buckets.first?.start == start + day)
        #expect(merged.harnesses.first { $0.harness == "pi" }?.threads == 3)
        #expect(merged.harnesses.first { $0.harness == "pi" }?.amount.reported == 3)
        #expect(merged.models.count == 1 && merged.models[0].amount.tokens == 1_065)
        #expect(merged.spaces.count == 1 && merged.spaces[0].threads == 3)
        #expect(merged.prices["ollama/qwen3-coder"] != nil)
        #expect(UsageMerge.merge([]) == nil)
    }

    @Test func thePageSaysWhatWasReportedEstimatedAndUnpriced() {
        var muse = UsageAmount(input: 1_000_000, output: 82_000_000, cacheRead: 99_000_000, estimated: 46.1, saved: 10)
        muse.unpricedTokens = 0
        let pi = UsageAmount(input: 10_000_000, output: 2_000_000, cacheRead: 1_198_000_000, reported: 412.8, saved: 1_300.4)
        var data = dashboard(1_800_000_000_000, pi: pi, muse: muse)
        data.models.append(.init(model: "ollama/qwen3-coder", harness: "pi", amount: UsageAmount(input: 12_000_000, unpricedTokens: 12_000_000)))
        data.models.append(.init(model: UsageDashboard.summariesModel, harness: "pi", amount: UsageAmount(input: 20_000_000, output: 6_000_000, reported: 11.3)))
        let page = UsagePage(data, coverage: [UsageCoverage(name: "Studio Mac", threads: 31, problem: .noAnswer)], zone: TimeZone(identifier: "UTC")!)

        #expect(page.tiles.map(\.title) == ["Cost", "Tokens", "Cache hit", "Threads"])
        #expect(page.tiles[0].value == "$458.90")
        #expect(page.tiles[0].detail == "$412.80 reported · $46.10 estimated")
        #expect(page.tiles[2].detail == "Saved $1,310.40 against uncached input")
        #expect(page.tiles[3].value == "3")
        #expect(page.tiles[3].detail == "$152.97 a thread on average")
        #expect(page.coverage.first?.sentence == "Studio Mac didn’t answer, so its 31 threads aren’t counted.")
        #expect(page.coverage.first?.short == "Studio Mac didn’t answer; its threads aren’t counted.")
        #expect(UsageCoverage(name: "Air", threads: 0, problem: .tooOld).sentence == "Air needs a newer Shepherd, so its threads aren’t counted.")
        #expect(page.chartTitle == "Cost per day")
        #expect(page.legend.map(\.title) == ["Pi", "Muse Code, estimated"])
        #expect(page.harnesses.map(\.cost) == ["$412.80", "≈ $46.10"])
        #expect(page.harnesses.first?.tokens == "1.21B")
        #expect(page.footnote == "Pi prices each call at the model’s list price. Muse Code doesn’t, so ≈ marks a cost Shepherd estimated from the same list prices.")
        let qwen = page.models.first { $0.model == "ollama/qwen3-coder" }
        #expect(qwen?.cost == nil, "a model with no price offers Set price")
        #expect(qwen?.cacheHit == "—")
        #expect(page.models.first { $0.model == UsageDashboard.summariesModel }?.title == "Titles and summaries")
        #expect(page.models.first { $0.model == "anthropic/claude-sonnet-5" }?.shortTitle == "claude-sonnet-5")
        #expect(page.spaces.map(\.title) == ["acme-web", "No space"])
        #expect(page.bars.count == 7 && page.bars.last?.segments.count == 2)
        #expect(page.ticks.count == 4 && page.ticks.last == "$0")
        #expect(page.dates.count == 5)

        let musePage = UsagePage(data, harness: "muse")
        #expect(musePage.tiles[0].value == "$46.10")
        #expect(musePage.harnesses.map(\.harness) == ["muse"])
        #expect(musePage.spaces.map(\.title) == ["No space"])
    }

    @Test func anEmptyPeriodSaysSo() {
        let page = UsagePage(UsageDashboard(period: .month, measuredAt: 0))
        #expect(page.isEmpty)
        #expect(page.emptyTitle == "No usage in the last 30 days")
    }

    @Test func limitsComeFromTheAccountTheHarnessesModelsUse() throws {
        let openai = HostProviderStatus(id: "openai-codex", name: "OpenAI", badge: "Subscription", auth: .signedIn, detail: "ChatGPT Pro",
                                        usage: [HostUsageWindow(name: "5-hour", usedPercent: 18), HostUsageWindow(name: "Week", usedPercent: 44)])
        let anthropic = HostProviderStatus(id: "anthropic", name: "Anthropic", badge: "Subscription", auth: .signedIn, detail: "Claude Max",
                                           usage: [HostUsageWindow(name: "5-hour", usedPercent: 86.4), HostUsageWindow(name: "Week", usedPercent: 57)])
        let limits = try #require(UsageLimits.pick([openai, anthropic], providers: ["anthropic"]))
        #expect(limits.account == "Claude Max")
        #expect(limits.line == "Anthropic · Claude Max")
        #expect(limits.windows.map(\.short) == ["5h", "Week"])
        #expect(limits.windows.map(\.percent) == ["86%", "57%"])
        #expect(limits.windows.map(\.hot) == [true, false])
        #expect(UsageLimits.pick([openai], providers: [])?.account == "ChatGPT Pro")
        let signedOut = HostProviderStatus(id: "x", name: "X", badge: "", auth: .notSignedIn, usage: [HostUsageWindow(name: "Week", usedPercent: 1)])
        #expect(UsageLimits.pick([signedOut], providers: []) == nil)
    }

    @Test func thePriceSheetTakesNumbersAndPreviewsThePeriod() {
        #expect(UsagePriceForm(input: "0.40", output: "1.60").price == UsagePrice(input: 0.4, output: 1.6))
        #expect(UsagePriceForm(input: "$0,40", output: "1.6", cacheRead: "0.1").price == UsagePrice(input: 0.4, output: 1.6, cacheRead: 0.1))
        #expect(UsagePriceForm(input: "", output: "1").price == nil)
        #expect(UsagePriceForm(input: "1", output: "x").price == nil)
        #expect(UsagePriceForm(input: "-1", output: "1").price == nil)
        #expect(UsagePriceForm(UsagePrice(input: 3, output: 15)).cacheRead == "")
        let amount = UsageAmount(input: 12_000_000, unpricedTokens: 12_000_000)
        #expect(UsagePriceForm.preview(amount, price: UsagePrice(input: 0.5, output: 1), period: .month) == "12M tokens over 30 days · about $6.00 at this price")
        #expect(UsagePriceForm.preview(amount, price: nil, period: .week) == "12M tokens over 7 days")
    }

    /// Every Mac is asked at once; one that is offline, too old or fails is a coverage line, and the others still count.
    @MainActor @Test func theModelAsksEveryMacAndListsThoseThatDidntAnswer() async throws {
        let start = 1_800_000_000_000.0
        let good = StubUsageClient(.success(dashboard(start, pi: UsageAmount(input: 10, reported: 1))))
        let failing = StubUsageClient(.failure(RemoteHostClientError.rejected(code: "read_failed", message: "disk")))
        let usage = RemoteProtocol.usageDashboardCapability
        let model = UsageDashboardModel(hosts: [
            UsageHost(id: UUID(), name: "Build Mac", client: good, capabilities: [usage], threads: 4),
            UsageHost(id: UUID(), name: "Studio Mac", client: nil, capabilities: [], threads: 31),
            UsageHost(id: UUID(), name: "Old Mac", client: StubUsageClient(.success(dashboard(start, pi: .init()))), capabilities: [], threads: 2),
            UsageHost(id: UUID(), name: "Sad Mac", client: failing, capabilities: [usage], threads: 1),
        ], zone: TimeZone(identifier: "UTC")!)
        await model.reload()
        #expect(model.phase == .loaded)
        let page = try #require(model.page)
        #expect(page.tiles[0].value == "$1.00")
        #expect(page.coverage.map(\.name) == ["Studio Mac", "Old Mac", "Sad Mac"])
        #expect(page.coverage.map(\.problem) == [.noAnswer, .tooOld, .failed("disk")])
        #expect(page.harnesses.first?.limits?.account == "Claude Max")

        try await model.setPrice(UsagePrice(input: 1, output: 2), for: "meta/muse-code")
        #expect(good.prices["meta/muse-code"] == UsagePrice(input: 1, output: 2))
        #expect(good.dashboardReads == 2)
    }

    /// Antigravity's limits are asked of a Mac only when it has Antigravity threads in the period, and its row's detail,
    /// agy's version, is no plan name.
    @MainActor @Test func antigravitysLimitsAreAskedOnlyWhereItRan() async throws {
        let start = 1_800_000_000_000.0, usage = RemoteProtocol.usageDashboardCapability
        let without = StubUsageClient(.success(dashboard(start, pi: UsageAmount(input: 10, reported: 1))))
        var ran = dashboard(start, pi: UsageAmount(input: 10, reported: 1))
        ran.harnesses.append(.init(harness: "antigravity", threads: 1, amount: UsageAmount(input: 5)))
        let with = StubUsageClient(.success(ran))
        for client in [without, with] {
            let model = UsageDashboardModel(hosts: [UsageHost(id: UUID(), name: "Mac", client: client, capabilities: [usage])],
                                            zone: TimeZone(identifier: "UTC")!)
            await model.reload()
            guard client === with else { continue }
            let limits = try #require(model.page?.harnesses.first { $0.harness == "antigravity" }?.limits)
            #expect(limits.account == "Gemini models" && limits.line == "Google · Gemini models")
            #expect(limits.windows.map(\.short) == ["5h", "Week"] && limits.windows.map(\.name) == ["5-hour", "Week"])
        }
        #expect(!without.asked.contains("antigravity") && with.asked.contains("antigravity"))
    }

    /// The row takes both windows from one group, and the most used of limits that share a span.
    @Test func limitsShowOneGroupsWindows() throws {
        var status = HostProviderStatus(id: "google", name: "Google", badge: "Subscription", auth: .signedIn)
        status.usage = [HostUsageWindow(name: "Gemini models · Week", usedPercent: 10),
                        HostUsageWindow(name: "Claude and GPT models · 5-hour", usedPercent: 20),
                        HostUsageWindow(name: "Claude and GPT models · Week (Opus)", usedPercent: 30),
                        HostUsageWindow(name: "Claude and GPT models · Week (Sonnet)", usedPercent: 90)]
        let limits = try #require(UsageLimits.pick([status], providers: []))
        #expect(limits.account == "Claude and GPT models")
        #expect(limits.windows.map(\.name) == ["5-hour", "Week"] && limits.windows.map(\.percent) == ["20%", "90%"])
    }

    /// The page asks a Mac again once it says its accounts changed: the first answer can come before the limits do.
    @Test func aMacsAccountsChangingAsksItAgain() {
        let id = UUID()
        func host(_ revision: String) -> UsageHost { UsageHost(id: id, name: "Mac", client: nil, capabilities: [], revision: revision) }
        #expect(host("1").askKey == host("1").askKey && host("1").askKey != host("2").askKey)
    }

    /// A price goes to one Mac, and the fleet's sync takes it to the others: the Mac the page is narrowed to, else the first that
    /// answers; one that fails passes it on.
    @MainActor @Test func aPriceGoesToOneMacForTheFleetToShare() async throws {
        let start = 1_800_000_000_000.0
        let usage = RemoteProtocol.usageDashboardCapability
        let this = StubUsageClient(.success(dashboard(start, pi: .init())))
        let studio = StubUsageClient(.success(dashboard(start, pi: .init())))
        let studioID = UUID()
        let model = UsageDashboardModel(hosts: [
            UsageHost(id: UUID(), name: "This Mac", client: this, capabilities: [usage]),
            UsageHost(id: studioID, name: "Studio Mac", client: studio, capabilities: [usage]),
        ], zone: TimeZone(identifier: "UTC")!)
        let price = UsagePrice(input: 1, output: 2)

        try await model.setPrice(price, for: "meta/muse-code")
        #expect(this.priceWrites == 1 && studio.priceWrites == 0)

        model.host = studioID
        try await model.setPrice(nil, for: "meta/muse-code")
        #expect(this.priceWrites == 1 && studio.priceWrites == 1)

        model.host = nil
        this.refusesPrices = true
        try await model.setPrice(price, for: "meta/muse-code")
        #expect(studio.priceWrites == 2 && studio.prices["meta/muse-code"] == price)

        studio.refusesPrices = true
        await #expect(throws: RemoteHostClientError.self) { try await model.setPrice(price, for: "meta/muse-code") }
    }
}

private final class StubUsageClient: UsageClient, @unchecked Sendable {
    let answer: Result<UsageDashboard, Error>
    var prices: [String: UsagePrice] = [:]
    var dashboardReads = 0
    var priceWrites = 0
    var refusesPrices = false
    var asked: [String] = []

    init(_ answer: Result<UsageDashboard, Error>) { self.answer = answer }

    func usage(_ request: RemoteUsageRequest) async throws -> RemoteUsageResult {
        switch request {
        case .dashboard:
            dashboardReads += 1
            return .dashboard(try answer.get())
        case .setPrice(let model, let price):
            if refusesPrices { throw RemoteHostClientError.rejected(code: "write_failed", message: "disk") }
            priceWrites += 1
            prices[model] = price
            return .prices(prices)
        }
    }

    func hostInventory(_ request: RemoteHostInventoryRequest) async throws -> RemoteHostInventoryResult {
        if case .harnessAccounts(let harness) = request {
            asked.append(harness)
            guard harness == "antigravity" else { return .providers([]) }
            return .providers([HostProviderStatus(id: "google", name: "Google", badge: "Subscription", auth: .signedIn, detail: "1.6.3",
                                                  usage: [HostUsageWindow(name: "Gemini models · 5-hour", usedPercent: 10),
                                                          HostUsageWindow(name: "Gemini models · Week", usedPercent: 20)])])
        }
        guard case .providers = request else { return .providers([]) }
        return .providers([HostProviderStatus(id: "anthropic", name: "Anthropic", badge: "Subscription", auth: .signedIn, detail: "Claude Max",
                                              usage: [HostUsageWindow(name: "5-hour", usedPercent: 62)])])
    }
}
