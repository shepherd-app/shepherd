import AppKit
import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI
import SwiftUI
import Testing
@testable import ShepherdApp
@testable import ShepherdSessions

/// The Usage page (UsageA2) and its price sheet (UsageA2-price) in light and dark, drawn from the real data path: fixture
/// records priced and bucketed by the host's reader, two Macs' answers merged, then the page's own derivation. Fictional names only.
@Suite("Usage previews", .serialized, .mainActorExclusive, .enabled(if: Preview.enabled && !Preview.liveModel, "set SHEPHERD_PREVIEW_DIR (without SHEPHERD_LIVE_MODEL)"))
@MainActor
struct UsagePreviewTests {
    static let now = Date(timeIntervalSince1970: 1_790_000_000)
    static let utc = TimeZone(identifier: "UTC")!
    static let shape: [Double] = [0.55, 0.3, 0.8, 0.2, 0.25, 0.12, 0.2, 0.48, 0.2, 0.27, 0.8, 0.8, 0.07, 0.15, 0.8, 0.18, 0.3, 0.45, 0.17, 0.06,
                                  0.06, 0.33, 0.55, 0.8, 0.33, 0.24, 0.17, 0.06, 0.42, 0.6]

    /// A month of calls: Pi and Kestrel priced by the harness, Muse Code estimated from its list price, a local model with no price.
    static func dashboard(period: UsagePeriod = .month) -> UsageDashboard {
        let list = ["meta/muse-code": UsagePrice(input: 1.2, output: 4, cacheRead: 0.12)]
        var threads: [UsageDashboardReader.Thread] = []
        let spaces: [String?] = ["acme-web", "acme-web", "checkout-svc", "analytics-ingest", "docs-site", nil]
        func record(_ key: String, _ model: String, day: Int, input: Int, output: Int, cacheRead: Int, cost: Double) -> ProjectUsageReader.Record {
            .init(key: key, model: model, tokens: .init(input: input, output: output, cacheRead: cacheRead, cost: cost),
                  at: (now.timeIntervalSince1970 - Double(29 - day) * 86_400 - 3_600) * 1000)
        }
        for (index, space) in spaces.enumerated() {
            var pi: [ProjectUsageReader.Record] = [], kestrel: [ProjectUsageReader.Record] = [], muse: [ProjectUsageReader.Record] = []
            for (day, x) in shape.enumerated() where (day + index) % 2 == 0 || index == 0 {
                let scale = x * 6
                pi.append(record("p\(index)-\(day)", day % 3 == 0 ? "anthropic/claude-haiku-5" : "anthropic/claude-sonnet-5", day: day,
                                 input: Int(scale * 900_000), output: Int(scale * 120_000), cacheRead: Int(scale * 10_000_000), cost: scale * 3.2))
                kestrel.append(record("k\(index)-\(day)", "openai/gpt-6", day: day, input: Int(scale * 500_000), output: Int(scale * 60_000),
                                      cacheRead: Int(scale * 3_000_000), cost: scale * 1.35))
                muse.append(record("m\(index)-\(day)", "meta/muse-code", day: day, input: Int(scale * 300_000), output: Int(scale * 400_000),
                                   cacheRead: Int(scale * 1_500_000), cost: 0))
                if day % 5 == 0 {
                    pi.append(record("q\(index)-\(day)", "ollama/qwen3-coder", day: day, input: Int(scale * 400_000), output: Int(scale * 40_000),
                                     cacheRead: 0, cost: 0))
                    pi.append(record("s\(index)-\(day)", UsageDashboard.summariesModel, day: day, input: Int(scale * 800_000),
                                     output: Int(scale * 60_000), cacheRead: 0, cost: scale * 0.4))
                }
            }
            threads.append(.init(id: "pi-\(index)", harness: "pi", space: space, records: [pi]))
            threads.append(.init(id: "k-\(index)", harness: "kestrel", space: space, records: [kestrel]))
            if index % 2 == 0 { threads.append(.init(id: "m-\(index)", harness: "muse", space: space, records: [muse])) }
        }
        let query = UsageDashboardQuery(period: period, timeZone: "UTC", secondsFromGMT: 0)
        let half = threads.count / 2
        // Two Macs answer; the page adds them up.
        let one = UsageDashboardReader.dashboard(Array(threads[..<half]), query: query, now: now, listPrices: list, prices: [:])
        let two = UsageDashboardReader.dashboard(Array(threads[half...]), query: query, now: now, listPrices: list, prices: [:])
        return UsageMerge.merge([one, two])!
    }

    static let limits: [String: UsageLimits] = [
        "pi": UsageLimits.pick([HostProviderStatus(id: "anthropic", name: "Anthropic", badge: "Subscription", auth: .signedIn, detail: "Claude Max",
                                                   usage: [.init(name: "5-hour", usedPercent: 62), .init(name: "Week", usedPercent: 31)])], providers: ["anthropic"])!,
        "kestrel": UsageLimits.pick([HostProviderStatus(id: "openai", name: "OpenAI", badge: "Subscription", auth: .signedIn, detail: "ChatGPT Pro",
                                                        usage: [.init(name: "5-hour", usedPercent: 18), .init(name: "Week", usedPercent: 44)])], providers: [])!,
        "muse": UsageLimits.pick([HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .signedIn, activeAccount: "Muse",
                                                     usage: [.init(name: "5-hour", usedPercent: 86), .init(name: "Week", usedPercent: 57)])], providers: [])!,
    ]

    static func page(period: UsagePeriod = .month) -> UsagePage {
        UsagePage(dashboard(period: period), limits: limits,
                  coverage: [UsageCoverage(name: "Studio Mac", threads: 31, problem: .noAnswer)], zone: utc)
    }

    static func state(_ page: UsagePage?, phase: UsageDashboardModel.Phase = .loaded, period: UsagePeriod = .month) -> UsagePageState {
        UsagePageState(page: page, phase: phase, period: period, harnesses: ["pi", "kestrel", "muse"],
                       hosts: [UsageHostChoice(id: UUID(), name: "This Mac"), UsageHostChoice(id: UUID(), name: "Studio Mac")])
    }

    @Test func thePage() async throws {
        let page = Self.page()
        try await Preview.renderMatrix("usage-page", size: CGSize(width: 1180, height: 1180)) {
            UsagePageView(state: Self.state(page))
        }
        try await Preview.render("usage-page-24h", size: CGSize(width: 1180, height: 1180)) {
            UsagePageView(state: Self.state(Self.page(period: .day), period: .day))
        }
    }

    @Test func thePriceSheet() async throws {
        let row = try #require(Self.page().models.first { $0.model == "ollama/qwen3-coder" })
        #expect(row.cost == nil)
        try await Preview.render("usage-price", size: CGSize(width: 440, height: 300)) {
            UsagePriceSheet(row: row, period: .month) { _ in }
        }
    }

    @Test func loadingEmptyAndFailed() async throws {
        try await Preview.render("usage-loading", size: CGSize(width: 900, height: 400)) {
            UsagePageView(state: Self.state(nil, phase: .loading))
        }
        try await Preview.render("usage-empty", size: CGSize(width: 900, height: 500)) {
            UsagePageView(state: Self.state(UsagePage(UsageDashboard(period: .month, measuredAt: 0), zone: Self.utc)))
        }
        try await Preview.render("usage-failed", size: CGSize(width: 900, height: 500)) {
            UsagePageView(state: Self.state(nil, phase: .failed("Studio Mac didn’t answer, so its 31 threads aren’t counted.")))
        }
    }
}
