import Foundation
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
import UIKit

/// Usage on iPhone and iPad (UsageA2-phone, UsageA2): one Mac answers with a month of made-up spend, priced by Pi and Kestrel and
/// estimated for Muse Code, with a local model that has no price; a second Mac is offline, so its threads aren't counted.
@MainActor
extension FixtureCatalog {
    static var usage: [FixtureScreen] {
        [FixtureScreen(name: "usage", hosts: UsageFixtures.hosts(), routes: [.home(.usage)]),
         // The first read still out, and a period nothing was spent in.
         FixtureScreen(name: "usage-loading", hosts: UsageFixtures.hosts(.unanswered), routes: [.home(.usage)]),
         FixtureScreen(name: "usage-empty", hosts: UsageFixtures.hosts(.empty), routes: [.home(.usage)]),
         // The sidebar hidden (iPad, iPhone Duo's inner display), so the page takes the window.
         FixtureScreen(name: "usage-wide", hosts: UsageFixtures.hosts(), routes: [.home(.usage)],
                       prepare: { app in
                           // After the layout has settled on its own columns.
                           try? await Task.sleep(for: .seconds(2))
                           app.navigator.padColumns = .detailOnly
                       }),
         // Further down the page: By harness, then By model and By space.
         FixtureScreen(name: "usage-middle", hosts: UsageFixtures.hosts(), routes: [.home(.usage)],
                       prepare: { _ in await UsageFixtures.scroll(screens: 1) }),
         FixtureScreen(name: "usage-end", hosts: UsageFixtures.hosts(), routes: [.home(.usage)],
                       prepare: { _ in await UsageFixtures.scroll(screens: .infinity) })]
    }
}

enum UsageFixtures {
    static let shape: [Double] = [0.55, 0.3, 0.8, 0.2, 0.25, 0.12, 0.2, 0.48, 0.2, 0.27, 0.8, 0.8, 0.07, 0.15, 0.8, 0.18, 0.3, 0.45, 0.17, 0.06,
                                  0.06, 0.33, 0.55, 0.8, 0.33, 0.24, 0.17, 0.06, 0.42, 0.6]

    static func dashboard(_ query: UsageDashboardQuery) -> UsageDashboard {
        let day = 86_400_000.0
        let now = Date().timeIntervalSince1970 * 1000
        let count = query.period.buckets
        let start = (now / day).rounded(.down) * day - Double(count - 1) * (query.period.hourly ? day / 24 : day)
        let step = query.period.hourly ? day / 24 : day
        func amount(_ x: Double, input: Double, output: Double, cache: Double, reported: Double = 0, estimated: Double = 0) -> UsageAmount {
            UsageAmount(input: Int(x * input), output: Int(x * output), cacheRead: Int(x * cache), reported: x * reported, estimated: x * estimated,
                        saved: x * reported * 2.8)
        }
        var buckets: [UsageDashboard.Bucket] = []
        var pi = UsageAmount(), kestrel = UsageAmount(), muse = UsageAmount()
        for index in 0..<count {
            let x = shape[index % shape.count]
            let p = amount(x, input: 9_000_000, output: 1_200_000, cache: 70_000_000, reported: 18.2)
            let k = amount(x, input: 4_000_000, output: 600_000, cache: 26_000_000, reported: 7.5)
            let m = amount(x, input: 2_000_000, output: 900_000, cache: 9_000_000, estimated: 2.9)
            pi.add(p); kestrel.add(k); muse.add(m)
            buckets.append(.init(start: start + Double(index) * step,
                                 parts: [.init(harness: "kestrel", amount: k), .init(harness: "muse", amount: m), .init(harness: "pi", amount: p)]))
        }
        var qwen = UsageAmount(input: 12_000_000)
        qwen.unpricedTokens = 12_000_000
        pi.add(qwen)
        func share(_ total: UsageAmount, _ fraction: Double) -> UsageAmount {
            UsageAmount(input: Int(Double(total.input) * fraction), output: Int(Double(total.output) * fraction),
                        cacheRead: Int(Double(total.cacheRead) * fraction), reported: total.reported * fraction, estimated: total.estimated * fraction)
        }
        return UsageDashboard(
            period: query.period, measuredAt: now, buckets: buckets,
            harnesses: [.init(harness: "pi", threads: 82, amount: pi), .init(harness: "kestrel", threads: 41, amount: kestrel),
                        .init(harness: "muse", threads: 20, amount: muse)],
            models: [.init(model: "anthropic/claude-sonnet-5", harness: "pi", amount: share(pi, 0.88)),
                     .init(model: "anthropic/claude-haiku-5", harness: "pi", amount: share(pi, 0.1)),
                     .init(model: "openai/gpt-6", harness: "kestrel", amount: kestrel),
                     .init(model: "meta/muse-code", harness: "muse", amount: muse),
                     .init(model: "ollama/qwen3-coder", harness: "pi", amount: qwen)],
            spaces: [.init(name: "acme-web", harness: "pi", threads: 58, amount: share(pi, 0.6)),
                     .init(name: "checkout-svc", harness: "kestrel", threads: 41, amount: kestrel),
                     .init(name: "analytics-ingest", harness: "muse", threads: 20, amount: muse),
                     .init(name: "docs-site", harness: "pi", threads: 12, amount: share(pi, 0.1))])
    }

    static let providers: [HostProviderStatus] = [
        HostProviderStatus(id: "anthropic", name: "Anthropic", badge: "Subscription", auth: .signedIn, detail: "Claude Max",
                           usage: [HostUsageWindow(name: "5-hour", usedPercent: 62), HostUsageWindow(name: "Week", usedPercent: 31)]),
    ]
    static let kestrel: [HostProviderStatus] = [
        HostProviderStatus(id: "openai", name: "OpenAI", badge: "Subscription", auth: .signedIn, detail: "ChatGPT Pro",
                           usage: [HostUsageWindow(name: "5-hour", usedPercent: 18), HostUsageWindow(name: "Week", usedPercent: 44)]),
    ]
    static let muse: [HostProviderStatus] = [
        HostProviderStatus(id: "meta", name: "Meta", badge: "Subscription", auth: .signedIn, detail: "Muse subscription",
                           usage: [HostUsageWindow(name: "5-hour", usedPercent: 86), HostUsageWindow(name: "Week", usedPercent: 57)]),
    ]

    enum Answer { case spend, unanswered, empty }

    /// Scrolls the page (the window's widest scroll view, past the sidebar's) that many of its heights down.
    @MainActor static func scroll(screens: CGFloat) async {
        try? await Task.sleep(for: .seconds(2))
        func lists(_ view: UIView) -> [UIScrollView] {
            (view as? UIScrollView).map { [$0] } ?? view.subviews.flatMap(lists)
        }
        guard let window = ResizeFixtures.window() else { return FixtureCheck.report("FIXTURE CHECK FAILED: no window") }
        // A page that already fits (iPad held upright) has nothing to scroll.
        guard let page = lists(window).filter({ $0.contentSize.height > $0.bounds.height }).max(by: { $0.bounds.width < $1.bounds.width }),
              page.bounds.width > MobileLayout.sidebarWidth
        else { return }
        let end = page.contentSize.height + page.adjustedContentInset.bottom - page.bounds.height
        page.setContentOffset(CGPoint(x: 0, y: min(end, screens * page.bounds.height * 0.85 - page.adjustedContentInset.top)), animated: false)
    }

    @MainActor static func hosts(_ answer: Answer = .spend) -> [FixtureHostData] {
        var hosts = FixtureData.hosts()
        hosts[0].reply = { request in
            switch request {
            // A reply to a request never made leaves the read waiting.
            case .usage(let id, .dashboard(let query)):
                switch answer {
                case .spend: return .usage(id: id, result: .dashboard(dashboard(query)))
                case .unanswered: return .usage(id: id + 1_000_000, result: .dashboard(dashboard(query)))
                case .empty:
                    return .usage(id: id, result: .dashboard(UsageDashboard(
                        period: query.period, measuredAt: Date().timeIntervalSince1970 * 1000, buckets: [], harnesses: [],
                        models: [], spaces: [])))
                }
            case .usage(let id, .setPrice(let model, let price)): return .usage(id: id, result: .prices(price.map { [model: $0] } ?? [:]))
            case .hostInventory(let id, .providers): return .hostInventory(id: id, result: .providers(providers))
            case .hostInventory(let id, .harnessAccounts(let harness)):
                return .hostInventory(id: id, result: .providers(harness == "muse" ? muse : kestrel))
            default: return nil
            }
        }
        // The Studio answers; the MacBook Air is offline, so its threads aren't counted.
        return hosts.filter { $0.id == FixtureData.studio || !$0.online }
    }
}
