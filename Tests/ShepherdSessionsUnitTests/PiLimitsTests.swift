import Foundation
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

/// Settings ▸ Pi ▸ Limits' three rows pi reads from its settings.json (a file format, so a scratch file is fine).
@Suite("Pi limits")
struct PiLimitsTests {
    private let scratch = ScratchDirectories()

    private func scratchHome() throws -> PiHome {
        PiHome(directory: try scratch.make(), engine: PiHomeTests.engine, userHome: "/Users/me")
    }

    private func settings(_ home: PiHome) throws -> NSDictionary {
        try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: home.settings)) as? NSDictionary)
    }

    @Test func eachChoiceIsWrittenAsPiReadsItAndTheDefaultTakesItBack() throws {
        let home = try scratchHome()
        try Data(#"{"retry":{"baseDelayMs":9},"theme":"dark"}"#.utf8).write(to: home.settings)
        #expect(PiLimits.values(in: home).isEmpty)
        try PiLimits.set("retries", to: "5", in: home)
        try PiLimits.set("responseTimeout", to: "900000", in: home)
        try PiLimits.set("cacheWarming", to: "idle", in: home)
        #expect(try settings(home) == ["retry": ["baseDelayMs": 9, "maxRetries": 5], "httpIdleTimeoutMs": 900_000,
                                       "cacheWarming": "idle", "theme": "dark"])
        #expect(PiLimits.values(in: home) == ["retries": "5", "responseTimeout": "900000", "cacheWarming": "idle"])
        try PiLimits.set("retries", to: "0", in: home)
        #expect(try settings(home)["retry"] as? NSDictionary == ["baseDelayMs": 9, "enabled": false])
        #expect(PiLimits.values(in: home)["retries"] == "0")
        try PiLimits.set("retries", to: "3", in: home)
        try PiLimits.set("responseTimeout", to: nil, in: home)
        try PiLimits.set("cacheWarming", to: "streaming", in: home)
        #expect(try settings(home) == ["retry": ["baseDelayMs": 9], "cacheWarming": "streaming", "theme": "dark"])
        #expect(PiLimits.values(in: home).isEmpty)
    }
}
