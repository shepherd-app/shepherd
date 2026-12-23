import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
import ShepherdRemote
@testable import ShepherdSessions
import ShepherdTestSupport

/// The Usage page's prices between real scratch hosts: a price set on one Mac (`RemoteUsageRequest.setPrice`) reaches the
/// others' `usage-prices.json` through the fleet's sync, a cleared one goes from them too, and a Mac that was asleep catches up
/// on both without bringing a cleared price back.
@Suite("Fleet usage prices sync", .integrationTimeLimit)
struct FleetUsagePricesSyncTests {
    typealias Mac = FleetSyncTests.Mac

    static let qwen = "ollama/qwen3-coder"
    static let muse = "meta/muse-code"

    @discardableResult
    static func set(_ price: UsagePrice?, for model: String, on mac: Mac) async throws -> [String: UsagePrice] {
        guard case .prices(let prices) = try await mac.local.usage(.setPrice(model: model, price: price)) else {
            Issue.record("not prices")
            return [:]
        }
        return prices
    }

    @Test func aPriceSetOnOneMacAppearsOnTheOtherAndAClearTravelsToo() async throws {
        let (a, b) = try await FleetSyncTests.pair()
        defer { a.stop(); b.stop() }
        let price = UsagePrice(input: 0.4, output: 1.6, cacheRead: 0.1)

        try await Self.set(price, for: Self.qwen, on: a)
        try await eventually("Mac mini to hold the price") { b.server.usagePrices.prices()[Self.qwen] == price }
        #expect(b.server.fleetSyncWinner(FleetUsagePricesSource.unit(Self.qwen))?.macName == "MacBook Pro")

        // Either Mac's change is the fleet's: the mini's edit reaches the MacBook Pro.
        let cheaper = UsagePrice(input: 0.2, output: 0.8)
        try await Self.set(cheaper, for: Self.qwen, on: b)
        try await eventually("MacBook Pro to hold the mini's price") { a.server.usagePrices.prices()[Self.qwen] == cheaper }

        // Cleared on one, gone from both, and the other Mac's next look doesn't send it back.
        try await Self.set(nil, for: Self.qwen, on: a)
        try await eventually("Mac mini to clear the price") { b.server.usagePrices.prices()[Self.qwen] == nil }
        b.server.queue.sync { b.server.fleet?.syncEngine.localChanged() }
        let winner = try #require(a.server.fleetSyncWinner(FleetUsagePricesSource.unit(Self.qwen)))
        if case .deletion = winner.change {} else { Issue.record("the clear isn't the fleet's: \(winner.change)") }
        #expect(a.server.usagePrices.prices().isEmpty && b.server.usagePrices.prices().isEmpty)
    }

    @Test func aMacThatWasAsleepTakesNewPricesAndClearsOnWaking() async throws {
        let (a, b) = try await FleetSyncTests.pair()
        defer { a.stop() }
        let qwen = UsagePrice(input: 0.4, output: 1.6)
        try await Self.set(qwen, for: Self.qwen, on: a)
        try await eventually("Mac mini to hold the price") { b.server.usagePrices.prices()[Self.qwen] == qwen }

        let (dir, port) = (b.host.dir, b.port)
        b.stop(keepFiles: true)
        try await eventually("A to see B go") { try await a.read().peers.first?.link != .connected }
        let muse = UsagePrice(input: 1, output: 10)
        try await Self.set(muse, for: Self.muse, on: a)
        try await Self.set(nil, for: Self.qwen, on: a)

        let back = try await Mac("Mac mini", dir: dir, port: port)
        defer { back.stop() }
        try await eventually("the mini to take the new price and drop the cleared one") {
            back.server.usagePrices.prices() == [Self.muse: muse]
        }
        // Its own look at the file after waking doesn't resurrect the cleared price anywhere.
        back.server.queue.sync { back.server.fleet?.syncEngine.localChanged() }
        try await eventually("A to stay without the cleared price") { a.server.usagePrices.prices() == [Self.muse: muse] }
        #expect(back.server.usagePrices.prices() == [Self.muse: muse])
    }

    @Test func aDamagedPricesFileIsWaitedOutNeverReadAsNoPrices() async throws {
        let (a, b) = try await FleetSyncTests.pair()
        defer { a.stop(); b.stop() }
        let qwen = UsagePrice(input: 0.4, output: 1.6)
        try await Self.set(qwen, for: Self.qwen, on: a)
        try await eventually("Mac mini to hold the price") { b.server.usagePrices.prices()[Self.qwen] == qwen }

        let broken = Data("{ \"prices\": ".utf8)
        try broken.write(to: b.server.usagePrices.url, options: .atomic)
        b.server.queue.sync { b.server.fleet?.syncEngine.localChanged() }
        #expect(a.server.usagePrices.prices()[Self.qwen] == qwen, "a file that doesn't read cleared a price")
        let winner = try #require(b.server.fleetSyncWinner(FleetUsagePricesSource.unit(Self.qwen)))
        if case .deletion = winner.change { Issue.record("a file that doesn't read deleted a price") }
        #expect(try Data(contentsOf: b.server.usagePrices.url) == broken)
    }
}
