import Foundation
import Testing
import ShepherdCore
import ShepherdProtocol
@testable import ShepherdSessions
import ShepherdTestSupport

/// Late bootstrap history still has to land whole before the thread can serve.
@Suite("Thread history after a slow start", .integrationTimeLimit)
struct SlowStartHistoryTests {
    @Test func aPiSlowerThanTheDeadlineIsNotServedWithoutItsHistory() async throws {
        let t = try ThreadEventTests.Thread(bootstrap: false, env: ["STUB_PI_STARTUP_GATE": "release-pi", "STUB_PI_HISTORY_BYTES": "1048576"])
        defer { t.stop() }
        let decoding = Locked(false)
        let hold = DispatchSemaphore(value: 0)
        defer { hold.signal() }
        t.session.beforeOffQueueDecode = {
            decoding.withValue { $0 = true }
            hold.wait()
        }
        t.queue.async { t.state.bootstrap(timeout: 0.2) }
        try await eventually("the readiness deadline to expire") {
            await t.request(.snapshot()).failureCode == NativeThreadCode.unavailable
        }
        FileManager.default.createFile(atPath: t.dir.appendingPathComponent("release-pi").path, contents: nil)
        try await eventually("pi to answer state and start decoding its late history") {
            let hasState = await withCheckedContinuation { continuation in
                t.queue.async { continuation.resume(returning: t.state.piSessionID != nil) }
            }
            return hasState && decoding.current
        }

        #expect(await t.request(.snapshot()).failureCode == NativeThreadCode.unavailable, "not served empty while history is decoding")
        hold.signal()
        var landed: NativeThreadSnapshot?
        try await eventually("the history to land") {
            landed = await t.request(.snapshot()).snapshotValue
            return landed?.messages.isEmpty == false
        }
        #expect(landed?.clipped == false && landed?.clips == nil, "the history landed whole, so nothing is clipped")
    }

    /// A fetch that failed says the history is unread; the next one that lands whole clears it.
    @Test func aHistoryThatLandsAfterAFailedFetchIsNotClipped() async throws {
        let t = try ThreadEventTests.Thread()
        defer { t.stop() }
        _ = try await t.ready()
        await withCheckedContinuation { continuation in
            t.queue.async {
                t.state.historyUnread = true
                t.state.commit()
                continuation.resume()
            }
        }
        let unread = try await t.snapshot()
        #expect(unread.clips == NativeThreadClips(history: true) && unread.clipped)
        await withCheckedContinuation { continuation in
            t.queue.async { t.state.refreshMessages { _ in continuation.resume() } }
        }
        let landed = try await t.snapshot()
        #expect(landed.clipped == false && landed.clips == nil)
        #expect(landed.revision > unread.revision, "clients see the notice go")
    }

    /// A history bigger than one record comes in pages and the thread starts. A 23-hour thread's history was one 270 MB
    /// answer, over the 256 MiB record limit: the reader dropped it and the thread was never ready. Scaled down: 4 MiB of
    /// history under a 1 MiB limit.
    @Test func aHistoryOverTheRecordLimitLandsInPages() async throws {
        let t = try ThreadEventTests.Thread(bootstrap: false, env: ["STUB_PI_HISTORY_BYTES": String(4 * 1024 * 1024), "STUB_PI_LOG": "stdin.log"])
        defer { t.stop() }
        t.queue.sync { t.session.recordLimit = 1024 * 1024 }
        t.queue.async { t.state.bootstrap(timeout: 10) }
        var landed: NativeThreadSnapshot?
        try await eventually("the whole history to land", timeout: .seconds(20)) {
            landed = await t.request(.snapshot()).snapshotValue
            return landed != nil
        }
        let snapshot = try #require(landed)
        #expect(snapshot.clipped == false && snapshot.clips == nil)
        let log = try String(contentsOf: t.dir.appendingPathComponent("stdin.log"), encoding: .utf8)
        #expect(log.components(separatedBy: "\"get_messages\"").count - 1 > 4, "the history came in several pages")
        #expect(snapshot.messages.contains { $0.blocks.contains { $0.text == "seeded reply" } }, "the last page's reply is there")
        let rows = await withCheckedContinuation { continuation in t.queue.async { continuation.resume(returning: t.state.history.count) } }
        #expect(rows > 8, "every page's messages are in the history (\(rows) rows)")
    }
}
