import Foundation
import ShepherdProtocol

/// `usagePrice:<model>`: one price the person set on the Usage page (`usage-prices.json`), inline as the price's JSON. Like an MCP
/// server's entry, a unit is one model: the newest write for a model wins across the fleet, and a cleared price travels as the
/// unit's deletion, so a Mac that was asleep removes it too and never sends it back. Read and written through `UsagePriceStore`,
/// the store `RemoteUsageRequest.setPrice` writes, which tells the sync of its own saves (`SessionServer.remoteUsage`).
final class FleetUsagePricesSource: FleetUnitSource {
    static let kind = "usagePrice:"

    private let store: UsagePriceStore
    private var present: [String] = []

    init(_ store: UsagePriceStore) {
        self.store = store
    }

    static func unit(_ model: String) -> String { kind + model }

    /// One JSON text for a price, the same on every Mac.
    static func json(_ price: UsagePrice) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(price)) ?? Data()
    }

    var units: [String] { present }
    func owns(_ unit: String) -> Bool { unit.hasPrefix(Self.kind) }
    func storesBlob(_ unit: String) -> Bool { false }

    /// A file that doesn't read would look like no prices, and clear them on every Mac: wait until it does.
    var isReady: Bool { store.readablePrices() != nil }

    func read() -> [String: Data] {
        guard let prices = store.readablePrices() else { return [:] }
        var values: [String: Data] = [:]
        for (model, price) in prices {
            // A model whose name can't be a unit (very long, or with `..`) stays on this Mac.
            let unit = Self.unit(model)
            guard FleetUnit.isValid(unit) else { continue }
            values[unit] = Self.json(price)
        }
        present = Array(values.keys)
        return values
    }

    /// Any price is one the person chose.
    func isSeedable(_ unit: String, _ value: Data) -> Bool { true }

    func write(_ unit: String, _ value: Data?, origin: String) throws {
        guard unit.hasPrefix(Self.kind) else { return }
        let model = String(unit.dropFirst(Self.kind.count))
        guard !model.isEmpty, model.utf8.count <= 256 else { throw FleetUnitRefused(description: "\(unit) can't name a model") }
        var price: UsagePrice?
        if let value {
            // A price this build would write back differently (a field it doesn't know) is kept out, never rewritten as an edit.
            guard let decoded = try? JSONDecoder().decode(UsagePrice.self, from: value), decoded.isValid, Self.json(decoded) == value else {
                throw FleetUnitRefused(description: "\(unit) holds a price this version doesn't know")
            }
            price = decoded
        }
        try store.set(price, for: model)
    }
}
