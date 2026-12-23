import Foundation
import ShepherdProtocol

/// The prices the person set on the Usage page (`RemoteUsageRequest.setPrice`), by model, in dollars per million tokens:
/// `usage-prices.json` in the support folder. Shepherd estimates a model's cost with its price here before its list price, for
/// past use as well as future. A lock makes each read or write whole; a missing or damaged file reads as no prices. Fleet keeps
/// the file the same on every Mac (`FleetUsagePricesSource`).
public final class UsagePriceStore: @unchecked Sendable {
    private struct File: Codable {
        var prices: [String: UsagePrice] = [:]

        init(prices: [String: UsagePrice] = [:]) { self.prices = prices }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            prices = try c.decodeIfPresent([String: UsagePrice].self, forKey: .prices) ?? [:]
        }
    }

    public let url: URL
    private let lock = NSLock()

    public init(url: URL) {
        self.url = url
    }

    public func prices() -> [String: UsagePrice] {
        lock.withLock { read().prices }
    }

    /// The prices, or nil while the file is there and doesn't read: for the fleet, which must not take that for no prices.
    func readablePrices() -> [String: UsagePrice]? {
        lock.withLock {
            guard let data = try? Data(contentsOf: url) else {
                return FileManager.default.fileExists(atPath: url.path) ? nil : [:]
            }
            return (try? JSONDecoder().decode(File.self, from: data))?.prices
        }
    }

    /// Sets `model`'s price, or clears it with nil. Answers with every price afterwards.
    @discardableResult
    public func set(_ price: UsagePrice?, for model: String) throws -> [String: UsagePrice] {
        try lock.withLock {
            var file = read()
            guard file.prices[model] != price else { return file.prices }
            file.prices[model] = price
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(file).write(to: url, options: .atomic)
            return file.prices
        }
    }

    private func read() -> File {
        guard let data = try? Data(contentsOf: url) else { return File() }
        return (try? JSONDecoder().decode(File.self, from: data)) ?? File()
    }
}
