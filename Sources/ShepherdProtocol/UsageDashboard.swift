import Foundation

// The Usage page's wire: what one host's threads (and their helpers) spent in a period, summed on the host from each harness's own
// records, split by hour or day, harness, model and space (`RemoteRequest.usage`, `RemoteProtocol.usageDashboardCapability`). Each Mac
// answers for its own threads; a client asks every Mac it reaches and adds their answers up.

/// The page's periods: the last 24 hours by hour, else the last 7, 30 or 90 days by day.
public enum UsagePeriod: String, Codable, Hashable, Sendable, CaseIterable {
    case day = "24h", week = "7d", month = "30d", quarter = "90d"

    /// How many buckets the period has: 24 hours, or its days.
    public var buckets: Int {
        switch self {
        case .day: 24
        case .week: 7
        case .month: 30
        case .quarter: 90
        }
    }

    public var hourly: Bool { self == .day }
}

/// Where a call's dollars came from.
public enum UsageCostSource: String, Codable, Hashable, Sendable {
    /// The harness priced the call itself (pi and Kestrel price each call at the model's list price).
    case reported
    /// Shepherd priced it: tokens times the model's list price, or a price the person set.
    case estimated
    /// Nobody has a price for the model: its tokens count, its cost does not.
    case unpriced
}

/// A model's price in dollars per million tokens. Cache prices default to the input price.
public struct UsagePrice: Codable, Hashable, Sendable {
    public var input: Double
    public var output: Double
    public var cacheRead: Double?
    public var cacheWrite: Double?

    public init(input: Double, output: Double, cacheRead: Double? = nil, cacheWrite: Double? = nil) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
    }

    public var cacheReadRate: Double { cacheRead ?? input }
    public var cacheWriteRate: Double { cacheWrite ?? input }

    /// Whether the price charges for anything: a catalog's all-zero entry is no price.
    public var isPriced: Bool { input > 0 || output > 0 || cacheReadRate > 0 || cacheWriteRate > 0 }

    /// What `tokens` cost at this price, in dollars.
    public func cost(input: Int, output: Int, cacheRead: Int, cacheWrite: Int) -> Double {
        (Double(input) * self.input + Double(output) * self.output + Double(cacheRead) * cacheReadRate
            + Double(cacheWrite) * cacheWriteRate) / 1_000_000
    }

    /// What the cache reads saved against paying the input price for the same tokens.
    public func saved(cacheRead: Int) -> Double { max(0, Double(cacheRead) * (input - cacheReadRate) / 1_000_000) }

    /// A price fit to keep: finite, not negative.
    public var isValid: Bool {
        [input, output, cacheRead ?? 0, cacheWrite ?? 0].allSatisfy { $0.isFinite && $0 >= 0 && $0 < 1_000_000 }
    }
}

/// Tokens and dollars, with where the dollars came from.
public struct UsageAmount: Codable, Hashable, Sendable {
    /// Uncached prompt tokens.
    public var input = 0
    public var output = 0
    public var cacheRead = 0
    public var cacheWrite = 0
    /// Dollars the harness reported.
    public var reported: Double = 0
    /// Dollars Shepherd estimated.
    public var estimated: Double = 0
    /// Of the tokens, those of calls nobody has a price for.
    public var unpricedTokens = 0
    /// What cache reads saved against the input price, where the model's price is known.
    public var saved: Double = 0

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite: Int = 0, reported: Double = 0, estimated: Double = 0,
                unpricedTokens: Int = 0, saved: Double = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.reported = reported
        self.estimated = estimated
        self.unpricedTokens = unpricedTokens
        self.saved = saved
    }

    public var tokens: Int { input + output + cacheRead + cacheWrite }
    public var cost: Double { reported + estimated }
    /// Cache reads over every prompt token; nil with no prompt tokens.
    public var cacheHit: Double? {
        let prompt = input + cacheRead + cacheWrite
        return prompt > 0 ? Double(cacheRead) / Double(prompt) : nil
    }

    public mutating func add(_ other: UsageAmount) {
        input += other.input
        output += other.output
        cacheRead += other.cacheRead
        cacheWrite += other.cacheWrite
        reported += other.reported
        estimated += other.estimated
        unpricedTokens += other.unpricedTokens
        saved += other.saved
    }

    private enum CodingKeys: String, CodingKey { case input, output, cacheRead, cacheWrite, reported, estimated, unpricedTokens, saved }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        input = try c.decodeIfPresent(Int.self, forKey: .input) ?? 0
        output = try c.decodeIfPresent(Int.self, forKey: .output) ?? 0
        cacheRead = try c.decodeIfPresent(Int.self, forKey: .cacheRead) ?? 0
        cacheWrite = try c.decodeIfPresent(Int.self, forKey: .cacheWrite) ?? 0
        reported = try c.decodeIfPresent(Double.self, forKey: .reported) ?? 0
        estimated = try c.decodeIfPresent(Double.self, forKey: .estimated) ?? 0
        unpricedTokens = try c.decodeIfPresent(Int.self, forKey: .unpricedTokens) ?? 0
        saved = try c.decodeIfPresent(Double.self, forKey: .saved) ?? 0
    }
}

/// What a client asks for: a period, bucketed in the client's time zone.
public struct UsageDashboardQuery: Codable, Hashable, Sendable {
    public var period: UsagePeriod
    /// The client's zone ("Europe/Lisbon"); `secondsFromGMT` when the host doesn't know it.
    public var timeZone: String
    public var secondsFromGMT: Int

    public init(period: UsagePeriod, timeZone: TimeZone = .current) {
        self.period = period
        self.timeZone = timeZone.identifier
        self.secondsFromGMT = timeZone.secondsFromGMT()
    }

    public init(period: UsagePeriod, timeZone: String, secondsFromGMT: Int) {
        self.period = period
        self.timeZone = timeZone
        self.secondsFromGMT = secondsFromGMT
    }

    /// The zone the buckets follow.
    public var zone: TimeZone { TimeZone(identifier: timeZone) ?? TimeZone(secondsFromGMT: secondsFromGMT) ?? .gmt }
}

/// One host's answer: its threads' spend in the period. Harness ids are `AgentEngine` raw values ("pi", "kestrel", "muse").
public struct UsageDashboard: Codable, Hashable, Sendable {
    /// One harness's part of a bucket, a model's or a space's.
    public struct Part: Codable, Hashable, Sendable {
        public var harness: String
        public var amount: UsageAmount
        public init(harness: String, amount: UsageAmount) {
            self.harness = harness
            self.amount = amount
        }
    }

    /// One hour or day, starting at `start` (milliseconds since the epoch).
    public struct Bucket: Codable, Hashable, Sendable {
        public var start: Double
        public var parts: [Part]
        public init(start: Double, parts: [Part] = []) {
            self.start = start
            self.parts = parts
        }
    }

    /// A harness's threads that spent in the period, and what they spent.
    public struct Harness: Codable, Hashable, Sendable {
        public var harness: String
        public var threads: Int
        public var amount: UsageAmount
        public init(harness: String, threads: Int, amount: UsageAmount) {
            self.harness = harness
            self.threads = threads
            self.amount = amount
        }
    }

    /// One model as one harness used it. `model` is "provider/model"; `UsageDashboard.summariesModel` is pi's compaction
    /// and branch summaries.
    public struct Model: Codable, Hashable, Sendable {
        public var model: String
        public var harness: String
        public var amount: UsageAmount
        public init(model: String, harness: String, amount: UsageAmount) {
            self.model = model
            self.harness = harness
            self.amount = amount
        }
    }

    /// One space's threads of one harness. `name` nil is No space.
    public struct Space: Codable, Hashable, Sendable {
        public var name: String?
        public var harness: String
        public var threads: Int
        public var amount: UsageAmount
        public init(name: String?, harness: String, threads: Int, amount: UsageAmount) {
            self.name = name
            self.harness = harness
            self.threads = threads
            self.amount = amount
        }
    }

    /// The model name pi's summaries are counted under.
    public static let summariesModel = "summaries"

    public var period: UsagePeriod
    /// Milliseconds since the epoch, on the host's clock.
    public var measuredAt: Double
    /// Oldest first; every bucket of the period, spent in or not.
    public var buckets: [Bucket]
    public var harnesses: [Harness]
    public var models: [Model]
    public var spaces: [Space]
    /// The prices the person set, by model.
    public var prices: [String: UsagePrice]

    public init(period: UsagePeriod, measuredAt: Double, buckets: [Bucket] = [], harnesses: [Harness] = [], models: [Model] = [],
                spaces: [Space] = [], prices: [String: UsagePrice] = [:]) {
        self.period = period
        self.measuredAt = measuredAt
        self.buckets = buckets
        self.harnesses = harnesses
        self.models = models
        self.spaces = spaces
        self.prices = prices
    }

    private enum CodingKeys: String, CodingKey { case period, measuredAt, buckets, harnesses, models, spaces, prices }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        period = try c.decode(UsagePeriod.self, forKey: .period)
        measuredAt = try c.decode(Double.self, forKey: .measuredAt)
        buckets = try c.decodeIfPresent([Bucket].self, forKey: .buckets) ?? []
        harnesses = try c.decodeIfPresent([Harness].self, forKey: .harnesses) ?? []
        models = try c.decodeIfPresent([Model].self, forKey: .models) ?? []
        spaces = try c.decodeIfPresent([Space].self, forKey: .spaces) ?? []
        prices = try c.decodeIfPresent([String: UsagePrice].self, forKey: .prices) ?? [:]
    }
}

/// What a client asks of a host's usage (`RemoteRequest.usage`).
public enum RemoteUsageRequest: Codable, Hashable, Sendable {
    /// The host's threads' spend in a period.
    case dashboard(UsageDashboardQuery)
    /// Set the price Shepherd estimates `model`'s cost with, or clear it (nil). Answers with the prices as they are.
    case setPrice(model: String, price: UsagePrice?)
}

/// A host's answer to `RemoteUsageRequest`.
public enum RemoteUsageResult: Codable, Hashable, Sendable {
    case dashboard(UsageDashboard)
    case prices([String: UsagePrice])
}
