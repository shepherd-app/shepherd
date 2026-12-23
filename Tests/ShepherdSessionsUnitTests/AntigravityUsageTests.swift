import Foundation
import ShepherdProtocol
import ShepherdTestKit
import Testing
@testable import ShepherdSessions

@Suite("Antigravity usage")
struct AntigravityUsageTests {
    private static let full = """
    {"overage_enabled":true,"groups":[
      {"name":"Gemini models","buckets":[
        {"id":"g5","name":"Five Hour Limit","window":"5h","remaining_fraction":0.38,"reset_time":"2027-01-02T15:00:00Z"},
        {"id":"gw","name":"Weekly Limit","window":"weekly","remaining_fraction":0.75,"reset_time":"2027-01-06T09:30:00.250Z"}]},
      {"name":"Claude and GPT models","buckets":[{"name":"Daily Limit","window":"daily","remaining_fraction":0}]}]}
    """

    private func windows(_ json: String) -> [HostUsageWindow]? { AntigravityUsage.windows(in: Data(json.utf8)) }

    @Test func aFullAnswerNamesEachWindowWithItsGroup() throws {
        let read = try #require(windows(Self.full))
        #expect(read.map(\.name) == ["Gemini models · 5-hour", "Gemini models · Week", "Claude and GPT models · Daily Limit"])
        #expect(read.map { $0.usedPercent.rounded() } == [62, 25, 100])
        #expect(read[0].resetsAt == 1_798_902_000 && read[1].resetsAt != nil && read[2].resetsAt == nil)
    }

    @Test func theQuotaMaySitOneLevelInside() {
        #expect(windows(#"{"quota":\#(Self.full),"credits":{"available":4}}"#) == windows(Self.full))
        #expect(windows(#"{"report":\#(Self.full)}"#) == windows(Self.full))
    }

    @Test func bucketsWithNothingToDrawAreLeftOutAndOneGroupNeedsNoName() throws {
        let read = try #require(windows(#"""
        {"groups":[{"name":"Gemini models","buckets":[
          {"name":"Weekly Limit","window":"weekly","remaining_fraction":0.5},
          {"name":"Off","disabled":true,"remaining_fraction":0.5},
          {"name":"Unknown"},
          {"name":"Counted","remaining_amount":12},
          {"name":"Wrong","remaining_fraction":3}]}]}
        """#))
        #expect(read == [HostUsageWindow(name: "Week", usedPercent: 50)])
    }

    @Test func limitsOverOneSpanKeepTheirOwnNames() throws {
        let read = try #require(windows(#"""
        {"groups":[{"name":"Gemini models","buckets":[
          {"name":"Pro weekly","window":"weekly","remaining_fraction":0.9},
          {"name":"Flash weekly","window":"weekly","remaining_fraction":0.1},
          {"window":"5h","remaining_fraction":1},
          {"window":"5h","remaining_fraction":1}]}]}
        """#))
        #expect(read.map(\.name) == ["Week (Pro weekly)", "Week (Flash weekly)", "5-hour (1)", "5-hour (2)"])
    }

    @Test func aPlanWithOnlyInformationalGroupsHasNoMeter() {
        #expect(windows(#"{"groups":[{"name":"Shared pool","description":"Your organization’s pool.","buckets":[]}]}"#) == [])
        #expect(windows(#"{"groups":[]}"#) == [])
    }

    @Test func anAnswerWithoutAQuotaIsUnreadable() {
        for text in ["", "quota info unavailable", "[]", "{}", #"{"error":"not signed in"}"#, #"{"groups":"none"}"#,
                     #"{"groups":[{"buckets":[{"remaining_fraction":"half"}]}]}"#] {
            #expect(windows(text) == nil, "\(text)")
        }
    }

    @Test func aWindowThatHasResetIsNoLongerKnownAndClearingForgets() throws {
        let home = try makeScratchDirectory("agy-usage")
        defer { try? FileManager.default.removeItem(at: home) }
        let kept = AntigravityUsage.Snapshot(observedAt: 100, windows: [.init(name: "Week", usedPercent: 10, resetsAt: 200),
                                                                        .init(name: "5-hour", usedPercent: 20, resetsAt: 400)])
        try JSONEncoder().encode(kept).write(to: home.appendingPathComponent("subscription-usage.json"))
        let usage = AntigravityUsage(home: home)
        #expect(usage.known(now: 150) == kept)
        #expect(usage.known(now: 300)?.windows.map(\.name) == ["5-hour"])
        #expect(usage.known(now: 500) == nil)
        usage.clear()
        #expect(usage.known(now: 150) == nil)
    }
}
