import Foundation
import Testing
import ShepherdCore
import ShepherdTestSupport
@testable import ShepherdSessions

/// An index that was dropped, because its folder stopped looking like a checkout or held too many files, comes back.
@Suite("Fleet content index retry", .integrationTimeLimit)
struct FleetContentIndexRetryTests {
    private struct Checkout {
        let base: URL
        let root: URL

        init(files: [String]) throws {
            base = try makeScratchDirectory("retry")
            root = base.appendingPathComponent("acme-web", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            for path in files { try write(path) }
        }

        func write(_ path: String) throws {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("\(path)\n".utf8).write(to: url)
        }

        func index(maxFiles: Int = FleetContentIndex.maxFiles,
                   isCheckout: @escaping @Sendable (String) -> Bool = { _ in true },
                   clock: @escaping @Sendable () -> Date = Date.init) -> FleetContentIndex {
            let index = FleetContentIndex(root: root.path, storage: base.appendingPathComponent("index", isDirectory: true),
                                          isCheckout: isCheckout, maxFiles: maxFiles, clock: clock)
            index.queue.sync { index.start() }
            return index
        }

        func close(_ index: FleetContentIndex) {
            index.queue.sync { index.stop() }
            try? FileManager.default.removeItem(at: base)
        }
    }

    @Test func aCheckThatFailedOnceIsTriedAgainAndEventsAreFollowed() async throws {
        let checkout = try Checkout(files: ["a.txt", "src/b.txt"])
        let checks = Locked(0)
        let index = checkout.index(isCheckout: { _ in checks.withValue { $0 += 1; return $0 > 1 } })
        defer { checkout.close(index) }
        #expect(index.stateNow == .notGit && index.queue.sync { index.entries.isEmpty })

        index.queue.sync { index.retryIfDropped() }
        #expect(index.stateNow == .ready)
        #expect(index.queue.sync { Set(index.entries.keys) } == ["a.txt", "src/b.txt"])
        try checkout.write("later.txt")
        try await eventually("an event for the new file") { index.settle(); return index.queue.sync { index.entries["later.txt"] != nil } }

        let rescans = index.queue.sync { index.rescans }
        index.queue.sync { index.retryIfDropped() }
        #expect(index.queue.sync { index.rescans } == rescans, "a healthy index is left alone")
    }

    @Test func aCheckoutOverTheLimitIsHashedAgainOnlyOnceItFits() throws {
        let checkout = try Checkout(files: ["a.txt", "b.txt", "c.txt"])
        let now = Locked(Date(timeIntervalSince1970: 4_000_000_000))
        let index = checkout.index(maxFiles: 2, clock: { now.current })
        defer { checkout.close(index) }
        try #require(index.stateNow == .tooLarge)

        let hashed = index.queue.sync { index.filesHashed }
        index.queue.sync { index.retryIfDropped() }
        #expect(index.stateNow == .tooLarge && index.queue.sync { index.filesHashed } == hashed)

        try FileManager.default.removeItem(at: checkout.root.appendingPathComponent("c.txt"))
        index.queue.sync { index.retryIfDropped() }
        #expect(index.stateNow == .tooLarge, "the timer looks once an hour")
        now.withValue { $0 += FleetContentIndex.tooLargeRetryInterval }
        index.queue.sync { index.retryIfDropped() }
        #expect(index.stateNow == .ready)
        #expect(index.queue.sync { Set(index.entries.keys) } == ["a.txt", "b.txt"])
    }

    @Test func aDispatchDoesNotWaitForTheHour() async throws {
        let checkout = try Checkout(files: ["a.txt", "b.txt"])
        let index = checkout.index(maxFiles: 1)
        defer { checkout.close(index) }
        index.queue.sync { index.retryIfDropped() }
        try FileManager.default.removeItem(at: checkout.root.appendingPathComponent("b.txt"))

        await index.retryForDispatch()
        #expect(index.stateNow == .ready)
    }

    @Test func leavingOutTheBigFolderIndexesACheckoutThatWasTooLarge() throws {
        let checkout = try Checkout(files: ["a.txt", "data/1", "data/2", "data/3"])
        let index = checkout.index(maxFiles: 2)
        defer { checkout.close(index) }
        try #require(index.stateNow == .tooLarge)

        index.queue.sync { index.setExclusions(FleetExclusions(overrides: .init(excluded: ["data"]))) }
        #expect(index.stateNow == .ready)
        #expect(index.queue.sync { Set(index.entries.keys) } == ["a.txt"])
    }

    @Test func aRoundOfChecksRunsTwoAtATimeAndStopsWhenNobodyIsPaired() async throws {
        let scratch = try ScratchServer()
        defer { scratch.stop() }
        let spaces = try (0..<6).map { n in
            let root = scratch.dir.appendingPathComponent("checkout-\(n)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            return Space(name: "acme-\(n)", path: root.path)
        }
        let holding = Locked(false)
        let asked = Locked(0)
        let release = DispatchSemaphore(value: 0)
        let server = scratch.server
        let service = FleetIndexService(queue: server.queue, directory: scratch.dir.appendingPathComponent("index"))
        // Every index is dropped at its first scan, so each check asks again and is held there.
        let indexes = await server.queue.testHop {
            service.isCheckout = { _ in
                if holding.current {
                    asked.withValue { $0 += 1 }
                    release.wait()
                }
                return false
            }
            service.host = .init(spaces: { spaces })
            service.setActive(true)
            return service.indexes()
        }
        defer { server.queue.sync { service.stop() } }
        defer { for _ in 0..<6 { release.signal() } }
        try #require(indexes.count == 6)
        for index in indexes { await index.queue.testHop {} }

        holding.withValue { $0 = true }
        await server.queue.testHop {
            service.verifyAll()
            service.verifyAll()
        }
        try await eventually("two checks to be asking") { asked.current == 2 }
        // Queued ahead of anything the two checks report back, so none starts after it.
        server.queue.async { service.setActive(false) }
        release.signal()
        release.signal()
        await server.queue.testHop {}
        await server.queue.testHop {}
        for index in indexes { await index.queue.testHop {} }
        #expect(asked.current == 2)
    }

    @Test func aFolderThatBecomesACheckoutIsIndexed() throws {
        let checkout = try Checkout(files: ["a.txt"])
        let index = checkout.index(isCheckout: FleetContentIndex.isCheckout)
        defer { checkout.close(index) }
        try #require(index.stateNow == .notGit)

        try FileManager.default.createDirectory(at: checkout.root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        index.queue.sync { index.retryIfDropped() }
        #expect(index.stateNow == .ready)
        #expect(index.queue.sync { Set(index.entries.keys) } == ["a.txt"])
    }
}
