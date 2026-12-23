import Foundation
import ShepherdCore
import ShepherdProtocol

/// The Usage page's sums for one host (`UsageDashboard`): every thread's records (`ProjectUsageReader`) in the period, each priced
/// once, and split by hour or day in the client's time zone, harness, model and space.
///
/// A record's dollars are the harness's own when it priced the call (pi and Kestrel price each call at the model's list price);
/// otherwise Shepherd estimates them from the price the person set for the model, else the model's list price; a model nobody has a
/// price for counts in tokens and never as $0 in cost. A call is counted once across the host, as in a Project's usage: a helper
/// forked from its thread, and a conversation handed to another harness, carry copies of calls already counted.
enum UsageDashboardReader {
    struct Thread {
        var id: String
        /// The harness that owns the thread (`Agent.engine`); its helpers and summaries count here too.
        var harness: String
        /// The space's name; nil for No space.
        var space: String?
        /// Every record file of the thread and then of its helpers, in that order.
        var records: [[ProjectUsageReader.Record]]
    }

    static func dashboard(_ threads: [Thread], query: UsageDashboardQuery, now: Date,
                          listPrices: [String: UsagePrice], prices: [String: UsagePrice]) -> UsageDashboard {
        let starts = bucketStarts(query, now: now)
        let periodStart = starts.first ?? 0
        var buckets = Array(repeating: [String: UsageAmount](), count: starts.count)
        var harnesses: [String: (threads: Int, amount: UsageAmount)] = [:]
        var models: [String: [String: UsageAmount]] = [:]
        var spaces: [String: (name: String?, harness: String, threads: Int, amount: UsageAmount)] = [:]
        var seen = Set<String>()
        for thread in threads {
            var spent = false
            var threadAmount = UsageAmount()
            for list in thread.records {
                for record in list where seen.insert(record.key).inserted {
                    guard let at = record.at, at >= periodStart, let index = bucket(at, starts) else { continue }
                    let amount = price(record, listPrices: listPrices, prices: prices)
                    spent = true
                    threadAmount.add(amount)
                    buckets[index][thread.harness, default: .init()].add(amount)
                    models[record.model, default: [:]][thread.harness, default: .init()].add(amount)
                }
            }
            guard spent else { continue }
            harnesses[thread.harness, default: (0, .init())].threads += 1
            harnesses[thread.harness, default: (0, .init())].amount.add(threadAmount)
            let key = (thread.space ?? "") + "\u{0}" + thread.harness
            spaces[key, default: (thread.space, thread.harness, 0, .init())].threads += 1
            spaces[key, default: (thread.space, thread.harness, 0, .init())].amount.add(threadAmount)
        }
        return UsageDashboard(
            period: query.period, measuredAt: now.timeIntervalSince1970 * 1000,
            buckets: zip(starts, buckets).map { start, parts in
                .init(start: start, parts: parts.map { .init(harness: $0.key, amount: $0.value) }.sorted { $0.harness < $1.harness })
            },
            harnesses: harnesses.map { .init(harness: $0.key, threads: $0.value.threads, amount: $0.value.amount) }
                .sorted { ($0.amount.cost, $0.amount.tokens, $1.harness) > ($1.amount.cost, $1.amount.tokens, $0.harness) },
            models: models.flatMap { model, byHarness in byHarness.map { .init(model: model, harness: $0.key, amount: $0.value) } }
                .sorted { ($0.amount.tokens, $1.model, $1.harness) > ($1.amount.tokens, $0.model, $0.harness) },
            spaces: spaces.values.map { .init(name: $0.name, harness: $0.harness, threads: $0.threads, amount: $0.amount) }
                .sorted { ($0.amount.cost, $0.threads, $1.name ?? "") > ($1.amount.cost, $1.threads, $0.name ?? "") },
            prices: prices)
    }

    /// One record's tokens and dollars: reported when the harness priced it, else estimated at the person's price or the list
    /// price, else unpriced.
    static func price(_ record: ProjectUsageReader.Record, listPrices: [String: UsagePrice], prices: [String: UsagePrice]) -> UsageAmount {
        let t = record.tokens
        var amount = UsageAmount(input: t.input, output: t.output, cacheRead: t.cacheRead, cacheWrite: t.cacheWrite)
        let known = [prices[record.model], listPrices[record.model]].compactMap { $0 }.first { $0.isPriced }
        if t.cost > 0 {
            amount.reported = t.cost
        } else if let known {
            amount.estimated = known.cost(input: t.input, output: t.output, cacheRead: t.cacheRead, cacheWrite: t.cacheWrite)
        } else {
            amount.unpricedTokens = t.total
        }
        if let known { amount.saved = known.saved(cacheRead: t.cacheRead) }
        return amount
    }

    /// Each bucket's start, oldest first, in milliseconds: the last 24 hours on the hour, or the period's days from midnight in
    /// the client's zone, the current hour or day last.
    static func bucketStarts(_ query: UsageDashboardQuery, now: Date) -> [Double] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = query.zone
        let count = query.period.buckets
        if query.period.hourly {
            let hour = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            return (0..<count).map { (hour.timeIntervalSince1970 - Double(count - 1 - $0) * 3600) * 1000 }
        }
        let today = calendar.startOfDay(for: now)
        return (0..<count).compactMap { offset in
            calendar.date(byAdding: .day, value: offset - (count - 1), to: today).map { $0.timeIntervalSince1970 * 1000 }
        }
    }

    /// The bucket `at` falls in: the last start at or before it.
    static func bucket(_ at: Double, _ starts: [Double]) -> Int? {
        guard let first = starts.first, at >= first else { return nil }
        var low = 0, high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= at { low = mid } else { high = mid - 1 }
        }
        return low
    }
}
