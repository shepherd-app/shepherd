import Foundation
import ShepherdProtocol

// The Usage page (Mac, iPhone and iPad): every Mac's answer added up (`UsageMerge`), then the words, bars and rows the views draw
// (`UsagePage`). Plain values; the views only draw them.

/// Adds up several hosts' answers to the same query: buckets by their start, harnesses, models and spaces by name.
public enum UsageMerge {
    public static func merge(_ dashboards: [UsageDashboard]) -> UsageDashboard? {
        guard let first = dashboards.first else { return nil }
        var buckets: [Double: [String: UsageAmount]] = [:]
        var harnesses: [String: (Int, UsageAmount)] = [:]
        var models: [String: UsageAmount] = [:]
        var spaces: [String: (String?, String, Int, UsageAmount)] = [:]
        var prices: [String: UsagePrice] = [:]
        for dashboard in dashboards {
            for bucket in dashboard.buckets {
                var parts = buckets[bucket.start] ?? [:]
                for part in bucket.parts { parts[part.harness, default: .init()].add(part.amount) }
                buckets[bucket.start] = parts
            }
            for row in dashboard.harnesses {
                harnesses[row.harness, default: (0, .init())].0 += row.threads
                harnesses[row.harness, default: (0, .init())].1.add(row.amount)
            }
            for row in dashboard.models { models[row.model + "\u{0}" + row.harness, default: .init()].add(row.amount) }
            for row in dashboard.spaces {
                let key = (row.name ?? "") + "\u{0}" + row.harness
                spaces[key, default: (row.name, row.harness, 0, .init())].2 += row.threads
                spaces[key, default: (row.name, row.harness, 0, .init())].3.add(row.amount)
            }
            prices.merge(dashboard.prices) { first, _ in first }
        }
        // Hosts a moment apart can straddle an hour or a midnight: keep the newest buckets the period holds.
        let starts = buckets.keys.sorted().suffix(first.period.buckets)
        return UsageDashboard(
            period: first.period, measuredAt: dashboards.map(\.measuredAt).max() ?? first.measuredAt,
            buckets: starts.map { start in
                .init(start: start, parts: (buckets[start] ?? [:]).map { .init(harness: $0.key, amount: $0.value) }.sorted { $0.harness < $1.harness })
            },
            harnesses: harnesses.map { .init(harness: $0.key, threads: $0.value.0, amount: $0.value.1) },
            models: models.map { key, amount in
                let parts = key.split(separator: "\u{0}", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                return .init(model: parts[0], harness: parts.count > 1 ? parts[1] : "", amount: amount)
            },
            spaces: spaces.values.map { .init(name: $0.0, harness: $0.1, threads: $0.2, amount: $0.3) },
            prices: prices)
    }
}

/// A harness's place in the page's colors: Pi in the primary text color, Kestrel in running blue, Muse Code (and any other) in
/// the tertiary text color.
public enum UsageTone: Hashable, Sendable {
    case primary, running, tertiary

    public static func of(_ harness: String) -> UsageTone {
        switch harness {
        case "pi": .primary
        case "kestrel": .running
        default: .tertiary
        }
    }
}

/// A Mac the page asks, and what became of it.
public struct UsageCoverage: Hashable, Sendable {
    public enum Problem: Hashable, Sendable {
        /// Not connected, or it didn't answer in time.
        case noAnswer
        /// Its Shepherd has no Usage page to answer with.
        case tooOld
        /// It answered with an error.
        case failed(String)
    }

    public var name: String
    /// Its threads as this client last knew them; nil when it doesn't.
    public var threads: Int?
    public var problem: Problem

    public init(name: String, threads: Int?, problem: Problem) {
        self.name = name
        self.threads = threads
        self.problem = problem
    }

    /// "Studio Mac didn't answer, so its 31 threads aren't counted."
    public var sentence: String {
        // A Mac never seen has no thread count to give: say so without a number.
        let its = threads.flatMap { $0 > 0 ? $0 : nil }.map { $0 == 1 ? "its 1 thread isn’t" : "its \($0) threads aren’t" } ?? "its threads aren’t"
        switch problem {
        case .noAnswer: return "\(name) didn’t answer, so \(its) counted."
        case .tooOld: return "\(name) needs a newer Shepherd, so \(its) counted."
        case .failed(let why): return "\(name) couldn’t read its usage (\(why)), so \(its) counted."
        }
    }

    /// The phone's shorter line: "Studio Mac didn't answer; its threads aren't counted."
    public var short: String {
        switch problem {
        case .noAnswer: "\(name) didn’t answer; its threads aren’t counted."
        case .tooOld: "\(name) needs a newer Shepherd; its threads aren’t counted."
        case .failed: "\(name) couldn’t read its usage; its threads aren’t counted."
        }
    }
}

/// A subscription account's limits, as the host that uses it last read them.
public struct UsageLimits: Hashable, Sendable {
    public struct Window: Hashable, Sendable, Identifiable {
        /// "5h", "Week" (the Mac's table).
        public var short: String
        /// "5-hour", "Week" (the phone's card).
        public var name: String
        /// 0...1 of the bar.
        public var fraction: Double
        /// "62%"
        public var percent: String
        /// Over 80%: drawn in lantern.
        public var hot: Bool
        public var id: String { name }
    }

    /// "Claude Max"
    public var account: String
    /// "Anthropic"
    public var provider: String
    public var windows: [Window]

    /// "Anthropic · Claude Max"
    public var line: String { provider == account ? account : "\(provider) · \(account)" }

    /// The first of `statuses` signed in with limit windows, the one of `providers` (most used first) when one matches.
    public static func pick(_ statuses: [HostProviderStatus], providers: [String]) -> UsageLimits? {
        let usable = statuses.filter { $0.isSignedIn && !($0.usage ?? []).isEmpty }
        let status = providers.lazy.compactMap { id in usable.first { $0.id == id } }.first ?? usable.first
        guard let status, let usage = status.usage else { return nil }
        // A plan with several groups names each window "group · span". The row shows one group: the one with the most of
        // an hour and a week window, else the first.
        let parsed = usage.map { window -> (group: String?, window: HostUsageWindow) in
            let parts = window.name.components(separatedBy: " · ")
            guard parts.count == 2 else { return (nil, window) }
            return (parts[0], HostUsageWindow(name: parts[1], usedPercent: window.usedPercent, resetsAt: window.resetsAt))
        }
        var names: [String?] = []
        for entry in parsed where !names.contains(entry.group) { names.append(entry.group) }
        let groups = names.map { name in
            let windows = parsed.filter { $0.group == name }.map(\.window)
            return (name: name, windows: windows, spans: [span(["hour", "minute"], in: windows), span(["week"], in: windows)].compactMap { $0 })
        }
        guard let best = groups.max(by: { $0.spans.count < $1.spans.count }) else { return nil }
        let windows = (best.spans.isEmpty ? Array(best.windows.prefix(2)) : best.spans).map { window in
            let used = max(0, window.usedPercent)
            return Window(short: short(window.name), name: window.name, fraction: min(1, used / 100),
                          percent: "\(Int(used.rounded()))%", hot: used > 80)
        }
        return UsageLimits(account: best.name ?? status.activeAccount ?? status.detail ?? status.name, provider: status.name, windows: windows)
    }

    /// The first window over one of `words`. Where several limits share that span ("Week (Pro)"), the most used of them,
    /// named by the span alone so it fits the row.
    private static func span(_ words: [String], in windows: [HostUsageWindow]) -> HostUsageWindow? {
        guard let first = windows.first(where: { window in words.contains { window.name.localizedCaseInsensitiveContains($0) } }) else { return nil }
        guard first.name.hasSuffix(")"), let cut = first.name.range(of: " (") else { return first }
        let name = String(first.name[..<cut.lowerBound])
        var most = windows.filter { $0.name.hasPrefix(name + " (") }.max { $0.usedPercent < $1.usedPercent } ?? first
        most.name = name
        return most
    }

    /// "5-hour" → "5h", "30-minute" → "30m"; other names as they are.
    static func short(_ name: String) -> String {
        for (word, letter) in [("-hour", "h"), ("-minute", "m")] where name.hasSuffix(word) {
            let count = name.dropLast(word.count)
            if Int(count) != nil { return count + letter }
        }
        return name
    }
}

/// Everything the Usage page draws for one period, harness and set of Macs.
public struct UsagePage: Equatable, Sendable {
    public struct Tile: Equatable, Sendable, Identifiable {
        public var title: String
        public var value: String
        public var detail: String?
        public var id: String { title }
    }

    public struct Legend: Equatable, Sendable, Identifiable {
        public var harness: String
        public var title: String
        public var tone: UsageTone
        public var id: String { harness }
    }

    /// One hour's or day's bar: each harness's part of the axis's top, bottom first.
    public struct Bar: Equatable, Sendable, Identifiable {
        public struct Segment: Equatable, Sendable {
            public var tone: UsageTone
            public var fraction: Double
        }
        public var id: Double
        public var segments: [Segment]
        /// "Sep 2, $14.20"
        public var spoken: String
    }

    public struct HarnessRow: Equatable, Sendable, Identifiable {
        public var harness: String
        public var title: String
        public var tone: UsageTone
        public var share: Double
        public var tokens: String
        public var cacheHit: String
        /// "$292.40", "≈ $46.10", "No price"
        public var cost: String
        public var limits: UsageLimits?
        public var id: String { harness }
    }

    public struct ModelRow: Equatable, Sendable, Identifiable {
        public var model: String
        /// The model's name ("anthropic/claude-sonnet-5"), or "Titles and summaries".
        public var title: String
        /// The phone's shorter name ("claude-sonnet-5").
        public var shortTitle: String
        /// A model's name is set in mono; the summaries row's words are not.
        public var mono: Bool
        public var share: Double
        public var tokens: String
        public var cacheHit: String
        /// nil when the model has no price: the row offers Set price.
        public var cost: String?
        /// The price the person set for it, if any (Edit and Clear Price).
        public var price: UsagePrice?
        /// Its tokens, for the price sheet's preview.
        public var amount: UsageAmount
        public var id: String { model }
    }

    public struct SpaceRow: Equatable, Sendable, Identifiable {
        public var title: String
        public var threads: String
        public var cost: String
        public var id: String { title }
    }

    public var coverage: [UsageCoverage]
    public var tiles: [Tile]
    /// "Cost per day", "Cost per hour"
    public var chartTitle: String
    public var legend: [Legend]
    public var bars: [Bar]
    /// The axis's labels, top first: "$24", "$16", "$8", "$0".
    public var ticks: [String]
    /// Five dates under the bars, oldest first: "Aug 26" … or hours.
    public var dates: [String]
    public var harnesses: [HarnessRow]
    /// What ≈ means; nil when nothing is estimated.
    public var footnote: String?
    public var models: [ModelRow]
    public var spaces: [SpaceRow]
    /// Nothing spent in the period.
    public var isEmpty: Bool
    /// "No usage in the last 30 days"
    public var emptyTitle: String
    /// The phone's summary under the total: "$412.80 reported · $46.10 estimated · 1.84B tokens · 92% cache hit"
    public var summary: String
    /// The total's figure alone: "$458.90"
    public var total: String

    public static func harnessTitle(_ harness: String) -> String {
        switch harness {
        case "pi": "Pi"
        case "kestrel": "Kestrel"
        case "muse": "Muse Code"
        default: harness.prefix(1).uppercased() + harness.dropFirst()
        }
    }

    /// `dashboard` (every Mac's, merged) for `harness` (nil: all of them). `limits`: each harness's account. `zone`: the client's.
    public init(_ dashboard: UsageDashboard, harness: String? = nil, limits: [String: UsageLimits] = [:], coverage: [UsageCoverage] = [],
                zone: TimeZone = .current, locale: Locale = Locale(identifier: "en_US")) {
        func keep(_ h: String) -> Bool { harness == nil || h == harness }
        let rows = dashboard.harnesses.filter { keep($0.harness) }
        var total = UsageAmount()
        for row in rows { total.add(row.amount) }
        let threads = rows.reduce(0) { $0 + $1.threads }
        self.coverage = coverage
        isEmpty = total.tokens == 0
        let span = switch dashboard.period {
        case .day: "24 hours"
        case .week: "7 days"
        case .month: "30 days"
        case .quarter: "90 days"
        }
        emptyTitle = "No usage in the last \(span)"
        let money = { (value: Double) in Self.money(value, locale: locale) }
        let tokens = { (value: Int) in Self.tokens(value, locale: locale) }

        // Tiles
        let costParts = [total.reported >= 0.005 ? "\(money(total.reported)) reported" : nil,
                         total.estimated >= 0.005 ? "\(money(total.estimated)) estimated" : nil].compactMap { $0 }
        self.total = money(total.cost)
        tiles = [
            Tile(title: "Cost", value: money(total.cost), detail: costParts.isEmpty ? nil : costParts.joined(separator: " · ")),
            Tile(title: "Tokens", value: tokens(total.tokens),
                 detail: total.unpricedTokens > 0 ? "\(tokens(total.unpricedTokens)) have no price" : nil),
            Tile(title: "Cache hit", value: total.cacheHit.map { Self.percent($0) } ?? "—",
                 detail: total.saved >= 0.005 ? "Saved \(money(total.saved)) against uncached input" : nil),
            Tile(title: "Threads", value: threads.formatted(.number.locale(locale)),
                 detail: threads > 0 && total.cost >= 0.005 ? "\(money(total.cost / Double(threads))) a thread on average" : nil),
        ]
        summary = (costParts + [total.tokens > 0 ? "\(tokens(total.tokens)) tokens" : nil,
                                total.cacheHit.map { "\(Self.percent($0)) cache hit" }].compactMap { $0 }).joined(separator: " · ")

        // Harnesses: largest cost first, then tokens.
        let order = rows.sorted { ($0.amount.cost, $0.amount.tokens, $1.harness) > ($1.amount.cost, $1.amount.tokens, $0.harness) }
        func estimatedOnly(_ a: UsageAmount) -> Bool { a.estimated >= 0.005 && a.reported < 0.005 }
        func cost(_ a: UsageAmount) -> String {
            if a.cost < 0.005, a.unpricedTokens > 0 { return "No price" }
            return (estimatedOnly(a) ? "≈ " : "") + money(a.cost)
        }
        let maxShare = max(total.tokens, 1)
        harnesses = order.map { row in
            HarnessRow(harness: row.harness, title: Self.harnessTitle(row.harness), tone: .of(row.harness),
                       share: Double(row.amount.tokens) / Double(maxShare), tokens: tokens(row.amount.tokens),
                       cacheHit: row.amount.cacheRead > 0 ? row.amount.cacheHit.map { Self.percent($0) } ?? "—" : "—",
                       cost: cost(row.amount), limits: limits[row.harness])
        }
        // The chart's legend, in the bars' stacking order from the bottom: Pi, Kestrel, then the rest.
        let stack = order.map(\.harness).sorted { (Self.rank($0), $0) < (Self.rank($1), $1) }
        legend = stack.map { h in
            let amount = rows.first { $0.harness == h }?.amount ?? .init()
            return Legend(harness: h, title: Self.harnessTitle(h) + (estimatedOnly(amount) ? ", estimated" : ""), tone: .of(h))
        }
        let reporters = order.filter { $0.amount.reported >= 0.005 }.map { Self.harnessTitle($0.harness) }
        let estimators = order.filter { estimatedOnly($0.amount) }.map { Self.harnessTitle($0.harness) }
        if estimators.isEmpty {
            footnote = nil
        } else if reporters.isEmpty {
            footnote = "≈ marks a cost Shepherd estimated from the models’ list prices."
        } else {
            let verb = reporters.count == 1 ? "prices" : "price"
            let doesnt = estimators.count == 1 ? "doesn’t" : "don’t"
            footnote = "\(Self.list(reporters)) \(verb) each call at the model’s list price. \(Self.list(estimators)) \(doesnt), "
                + "so ≈ marks a cost Shepherd estimated from the same list prices."
        }

        // The chart.
        chartTitle = dashboard.period.hourly ? "Cost per hour" : "Cost per day"
        let costs = dashboard.buckets.map { bucket in bucket.parts.filter { keep($0.harness) }.reduce(0) { $0 + $1.amount.cost } }
        let step = Self.step(for: costs.max() ?? 0)
        let top = step * 3
        ticks = (0...3).reversed().map { Self.axis(step * Double($0), locale: locale) }
        let dayFormat = Date.FormatStyle(timeZone: zone).locale(locale).month(.abbreviated).day()
        let hourFormat = Date.FormatStyle(timeZone: zone).locale(locale).hour()
        func label(_ start: Double) -> String {
            let date = Date(timeIntervalSince1970: start / 1000)
            return dashboard.period.hourly ? date.formatted(hourFormat) : date.formatted(dayFormat)
        }
        bars = zip(dashboard.buckets, costs).map { bucket, sum in
            let parts = stack.compactMap { h -> Bar.Segment? in
                let spent = bucket.parts.first { $0.harness == h }?.amount.cost ?? 0
                return spent > 0 && top > 0 ? .init(tone: .of(h), fraction: spent / top) : nil
            }
            return Bar(id: bucket.start, segments: parts, spoken: "\(label(bucket.start)), \(money(sum))")
        }
        let starts = dashboard.buckets.map(\.start)
        dates = starts.isEmpty ? [] : (0..<5).map { i in label(starts[(starts.count - 1) * i / 4]) }

        // Models: across harnesses unless one is picked; titles and summaries last among equals.
        var byModel: [String: UsageAmount] = [:]
        for row in dashboard.models where keep(row.harness) { byModel[row.model, default: .init()].add(row.amount) }
        models = byModel.filter { $0.value.tokens > 0 }
            .sorted { ($0.value.tokens, $1.key) > ($1.value.tokens, $0.key) }
            .map { model, amount in
                let summaries = model == UsageDashboard.summariesModel
                let short = model.split(separator: "/", maxSplits: 1).last.map(String.init) ?? model
                return ModelRow(model: model, title: summaries ? "Titles and summaries" : model,
                                shortTitle: summaries ? "Titles and summaries" : short, mono: !summaries,
                                share: Double(amount.tokens) / Double(maxShare), tokens: tokens(amount.tokens),
                                cacheHit: amount.cacheRead > 0 ? amount.cacheHit.map { Self.percent($0) } ?? "—" : "—",
                                cost: amount.cost < 0.005 && amount.unpricedTokens > 0 && !summaries ? nil : cost(amount),
                                price: dashboard.prices[model], amount: amount)
            }
        // Spaces: by cost; No space last among equals.
        var bySpace: [String: (Int, UsageAmount)] = [:]
        for row in dashboard.spaces where keep(row.harness) {
            bySpace[row.name ?? "", default: (0, .init())].0 += row.threads
            bySpace[row.name ?? "", default: (0, .init())].1.add(row.amount)
        }
        spaces = bySpace.sorted { ($0.value.1.cost, $0.value.0, $0.key.isEmpty ? 0 : 1, $1.key) > ($1.value.1.cost, $1.value.0, $1.key.isEmpty ? 0 : 1, $0.key) }
            .map { name, value in
                SpaceRow(title: name.isEmpty ? "No space" : name, threads: value.0.formatted(.number.locale(locale)),
                         cost: value.1.cost < 0.005 && value.1.unpricedTokens > 0 ? "No price" : money(value.1.cost))
            }
    }

    // MARK: Words

    /// "$458.90", "$1,310.40"
    public static func money(_ dollars: Double, locale: Locale = Locale(identifier: "en_US")) -> String {
        dollars.formatted(.currency(code: "USD").locale(locale))
    }

    /// "1.84B", "448M", "12M", "812"
    public static func tokens(_ count: Int, locale: Locale = Locale(identifier: "en_US")) -> String {
        count.formatted(.number.notation(.compactName).precision(.significantDigits(1...3)).locale(locale))
    }

    /// "92%"
    public static func percent(_ fraction: Double) -> String { "\(Int((fraction * 100).rounded()))%" }

    /// "Pi", "Pi and Kestrel", "Pi, Kestrel and Muse Code"
    static func list(_ names: [String]) -> String {
        names.count <= 1 ? names.first ?? "" : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    /// The order the bars stack in, bottom first.
    static func rank(_ harness: String) -> Int {
        switch harness {
        case "pi": 0
        case "kestrel": 1
        case "muse": 2
        default: 3
        }
    }

    /// A round step for three gridlines over `max`: 1, 2, 2.5 or 5 times a power of ten.
    static func step(for max: Double) -> Double {
        guard max > 0 else { return 1 }
        let raw = max / 3
        let power = pow(10, floor(log10(raw)))
        return [1, 2, 2.5, 5, 10].map { $0 * power }.first { $0 >= raw } ?? 10 * power
    }

    /// "$24", "$2.50", "$0.25"
    static func axis(_ dollars: Double, locale: Locale) -> String {
        dollars == dollars.rounded() ? dollars.formatted(.currency(code: "USD").precision(.fractionLength(0)).locale(locale))
            : money(dollars, locale: locale)
    }
}

/// The price sheet's fields as typed, and its words (UsageA2-price).
public struct UsagePriceForm: Equatable, Sendable {
    public var input: String
    public var output: String
    /// Empty: the input price.
    public var cacheRead: String
    public var cacheWrite: String

    public init(input: String = "", output: String = "", cacheRead: String = "", cacheWrite: String = "") {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    /// The fields filled from a price set before; empty for none.
    public init(_ price: UsagePrice?) {
        func text(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "" }
        self.init(input: text(price?.input), output: text(price?.output), cacheRead: text(price?.cacheRead), cacheWrite: text(price?.cacheWrite))
    }

    /// The price typed; nil until input and output are numbers and nothing typed is anything else.
    public var price: UsagePrice? {
        func number(_ text: String) -> Double?? {
            let trimmed = text.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "$", with: "")
            if trimmed.isEmpty { return .some(nil) }
            guard let value = Double(trimmed.replacingOccurrences(of: ",", with: ".")), value.isFinite, value >= 0 else { return nil }
            return .some(value)
        }
        guard case let input?? = number(input), case let output?? = number(output),
              case let cacheRead? = number(cacheRead), case let cacheWrite? = number(cacheWrite) else { return nil }
        let price = UsagePrice(input: input, output: output, cacheRead: cacheRead, cacheWrite: cacheWrite)
        return price.isValid ? price : nil
    }

    /// The sheet's explanation.
    public static func explanation(hasPrice: Bool) -> String {
        hasPrice ? "Shepherd uses this price to estimate this model’s cost, on every Mac, for past and future use."
            : "No harness reports a price for this model and the model list has none. Shepherd uses this price to estimate its cost, on every Mac, for past and future use."
    }

    /// "12M tokens over 30 days · about $6.10 at this price"
    public static func preview(_ amount: UsageAmount, price: UsagePrice?, period: UsagePeriod) -> String {
        let span = switch period {
        case .day: "24 hours"
        case .week: "7 days"
        case .month: "30 days"
        case .quarter: "90 days"
        }
        let tokens = "\(UsagePage.tokens(amount.tokens)) tokens over \(span)"
        guard let price else { return tokens }
        let cost = price.cost(input: amount.input, output: amount.output, cacheRead: amount.cacheRead, cacheWrite: amount.cacheWrite)
        return "\(tokens) · about \(UsagePage.money(cost)) at this price"
    }
}
