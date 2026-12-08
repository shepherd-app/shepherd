import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// The daily digest, built from loops' journals, readings and cycles with no model: a quiet day
/// builds nothing, and a busy one says what changed in the Loops page's words.
@Suite("Loop digest")
struct LoopDigestTests {
    static let since = 1_800_003_600.0 // yesterday's 09:00
    static let at = Date(timeIntervalSince1970: since + 24 * 3600)

    static func goal(_ id: String, _ name: String, metric: LoopMetricSpec?) -> Automation {
        var automation = Automation(id: AutomationID(rawValue: id), name: name, prompt: "work", cwd: "/tmp", trigger: .manual)
        automation.loop = LoopSpec(goal: "Better", metric: metric)
        return automation
    }

    static let latency = goal("a", "Checkout latency", metric: LoopMetricSpec(source: .command("bench"), unit: "ms", target: 300))
    static let security = goal("b", "Security", metric: LoopMetricSpec(source: .command("count"), unit: "alerts", target: 0))
    static let ci = goal("c", "CI health", metric: LoopMetricSpec(source: .ci(workflow: "ci.yml", measure: .passRate, runs: 20),
                                                                  unit: "%", better: .higher, target: 95))

    @Test func aQuietDayBuildsNoDigest() {
        // Steady readings, an old lesson, a pick that has waited since before the window.
        let history = LoopHistory(
            journal: [LoopJournalEntry(at: Self.since - 3600, kind: .lesson, text: "Old news")],
            readings: [LoopReading(at: Self.since - 600, value: 412), LoopReading(at: Self.since + 3600, value: 412),
                       LoopReading(at: Self.since + 7200, failure: "timed out")],
            cycles: [LoopCycle(number: 3, startedAt: Self.since - 7200, phase: .picking)])
        let digest = LoopDigest.build(day: "2027-01-16", at: Self.at, since: Self.since,
                                      loops: [.init(automation: Self.latency, history: history, goalState: .slipped),
                                              .init(automation: Self.security, history: LoopHistory(), goalState: nil)])
        #expect(digest == nil)
    }

    @Test func aBusyDayBuildsALinePerLoopThatChanged() throws {
        let latency = LoopHistory(
            readings: [LoopReading(at: Self.since - 600, value: 418), LoopReading(at: Self.since + 3600, value: 415),
                       LoopReading(at: Self.since + 7200, value: 412)],
            cycles: [LoopCycle(number: 6, startedAt: Self.since - 86_400, endedAt: Self.since - 3600, phase: .done),
                     LoopCycle(number: 7, startedAt: Self.since + 600, phase: .picking)])
        let security = LoopHistory(
            journal: [LoopJournalEntry(at: Self.since + 100, kind: .prMerged, cycle: 2, text: "PR #311 merged"),
                      LoopJournalEntry(at: Self.since + 200, kind: .lesson, cycle: 2, text: "Pin transitive upgrades.")],
            readings: [LoopReading(at: Self.since - 300, value: 3), LoopReading(at: Self.since + 300, value: 1)])
        let ci = LoopHistory(
            journal: [LoopJournalEntry(at: Self.since + 500, kind: .goalSlipped, text: "Slipped: 90%, target 95%")],
            readings: [LoopReading(at: Self.since - 300, value: 97), LoopReading(at: Self.since + 500, value: 90)])
        let digest = try #require(LoopDigest.build(day: "2027-01-16", at: Self.at, since: Self.since, loops: [
            .init(automation: Self.latency, history: latency, goalState: .slipped),
            .init(automation: Self.security, history: security, goalState: .slipped),
            .init(automation: Self.ci, history: ci, goalState: .slipped),
        ]))
        #expect(digest.day == "2027-01-16" && digest.builtAt == Self.at.timeIntervalSince1970)
        #expect(digest.items.map(\.name) == ["Checkout latency", "Security", "CI health"])
        // Still short of the target is no news; slipping since yesterday is.
        #expect(digest.items.map(\.goalState) == [nil, nil, .slipped])
        let first = digest.items[0]
        #expect(first.metric == 412 && first.change == -6 && first.cycles == 1 && first.picksWaiting == 1)
        #expect(digest.items[1].lessons == ["Pin transitive upgrades."] && digest.items[1].prsMerged == 1)
        #expect(digest.lines == [
            "Checkout latency: 418 → 412 ms · pick waits · 1 cycle",
            "Security: 3 → 1 alert · PR merged · 1 lesson",
            "CI health: 97 → 90% · slipped",
        ])
    }

    @Test func numbersReadAsTheBoardShowsThem() {
        #expect(LoopDigest.format(412, unit: "ms") == "412 ms")
        #expect(LoopDigest.format(97.5, unit: "%") == "97.5%")
        #expect(LoopDigest.format(0.97, unit: nil) == "0.97")
        #expect(LoopDigest.format(1, unit: "bugs") == "1 bug")
        #expect(LoopDigest.format(2, unit: "bugs") == "2 bugs")
        #expect(LoopDigest.format(1, unit: "ms") == "1 ms")
    }
}
