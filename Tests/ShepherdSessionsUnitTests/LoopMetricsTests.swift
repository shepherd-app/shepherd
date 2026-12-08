import Foundation
import Testing
import ShepherdCore
@testable import ShepherdSessions

/// Turning a metric source's output into a reading, with no processes: what counts as the number,
/// what is a failure, and how a workflow's runs become a pass rate or a median duration.
@Suite("Loop metrics")
struct LoopMetricsTests {
    @Test(arguments: [
        ("412\n", 412.0),
        (#"{"value": 0.97}"#, 0.97),
        ("Running checkout bench\nwarmup: 3 runs, 12.5s\n\u{1B}[32mp95: 1,204 ms\u{1B}[0m\n\n", 1204.0),
        ("building…\n" + #"{"value": -3, "unit": "ms"}"# + "\n", -3.0),
        ("  7  ", 7.0),
    ])
    func readsTheLastLinesNumber(output: String, value: Double) {
        #expect(LoopMetrics.parse(output) == value)
    }

    @Test(arguments: ["", "\n\n", "all good, nothing to report\n", #"{"value": "fast"}"#, #"{"value": true}"#,
                      "412\ndone\n", #"{"count": 3}"#])
    func outputWithoutAReadingIsAFailure(output: String) {
        #expect(LoopMetrics.parse(output) == nil)
    }

    @Test func aTimeoutOrOversizedOutputIsAFailureInWords() {
        #expect(LoopMetrics.failure(.timedOut).description == "The metric took longer than 120 seconds to read.")
        #expect(LoopMetrics.failure(.outputTooLarge).description == "The metric printed more than 64 KB.")
        let signedOut = LoopMetrics.failure(status: 4, errors: Data("To get started with GitHub CLI, please run:  gh auth login".utf8), output: Data())
        #expect(signedOut.description == "gh isn't signed in. Run gh auth login, then resume.")
        let exited = LoopMetrics.failure(status: 2, errors: Data("bench: no such target\n".utf8), output: Data())
        #expect(exited.description == "The metric's command exited with 2: bench: no such target")
    }

    @Test func ciPassRateCountsTheNewestFinishedRunsOnly() throws {
        // Newest first, as gh lists them: cancelled and skipped runs don't count.
        let runs = ["success", "cancelled", "failure", "success", "skipped", "timed_out", "success", "success", "failure"]
            .map { LoopMetrics.Run(conclusion: $0) }
        #expect(try LoopMetrics.ci(runs, measure: .passRate, count: 4) == 50)
        #expect(try LoopMetrics.ci(runs, measure: .passRate, count: 20) == Double(4) / 7 * 100)
        #expect(throws: LoopMetrics.Failure.self) { try LoopMetrics.ci([.init(conclusion: "cancelled")], measure: .passRate, count: 20) }
    }

    @Test func ciMedianDurationIsInSeconds() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func run(_ seconds: Double, _ conclusion: String = "success") -> LoopMetrics.Run {
            LoopMetrics.Run(conclusion: conclusion, startedAt: start, updatedAt: start.addingTimeInterval(seconds))
        }
        #expect(try LoopMetrics.ci([run(300), run(100), run(200)], measure: .medianDuration, count: 20) == 200)
        #expect(try LoopMetrics.ci([run(300), run(100), run(900, "cancelled"), run(200), run(400)], measure: .medianDuration, count: 20) == 250)
    }

    @Test func ghRunListOutputDecodes() throws {
        let json = #"[{"conclusion":"success","startedAt":"2027-01-15T08:00:00Z","updatedAt":"2027-01-15T08:04:00Z"},{"conclusion":"failure","startedAt":"2027-01-15T07:00:00Z","updatedAt":"2027-01-15T07:02:00Z"}]"#
        let runs = try LoopMetrics.parseRuns(Data(json.utf8))
        #expect(try LoopMetrics.ci(runs, measure: .passRate, count: 20) == 50)
        #expect(try LoopMetrics.ci(runs, measure: .medianDuration, count: 20) == 180)
        #expect(throws: LoopMetrics.Failure.self) { try LoopMetrics.parseRuns(Data("Not Found".utf8)) }
    }

    @Test func aGitHubCountSearchesTheLoopsRepositoryUnlessItNamesOne() {
        #expect(LoopMetrics.scopedQuery("is:issue is:open label:bug", repo: "acme/app") == "repo:acme/app is:issue is:open label:bug")
        #expect(LoopMetrics.scopedQuery("repo:acme/web is:open", repo: "acme/app") == "repo:acme/web is:open")
        #expect(LoopMetrics.scopedQuery("org:acme is:open", repo: "acme/app") == "org:acme is:open")
        #expect(LoopMetrics.scopedQuery("is:open", repo: nil) == "is:open")
    }

    @Test func goalStateFollowsTheTargetAndTheBaseline() {
        let latency = LoopMetricSpec(source: .command("bench"), unit: "ms", better: .lower, target: 300)
        #expect(latency.goalState(300, baseline: nil) == .met)
        #expect(latency.goalState(312, baseline: nil) == .working)
        #expect(latency.goalState(316, baseline: nil) == .slipped)
        // Better than the target before the last Reflect, now 4% past it: worse than that baseline.
        #expect(latency.goalState(312, baseline: 280) == .slipped)
        let passRate = LoopMetricSpec(source: .ci(workflow: "ci.yml", measure: .passRate, runs: 20), unit: "%", better: .higher, target: 98)
        #expect(passRate.goalState(99, baseline: nil) == .met)
        #expect(passRate.goalState(90, baseline: nil) == .slipped)
        let alerts = LoopMetricSpec(source: .command("count"), unit: "alerts", better: .lower, target: 0)
        #expect(alerts.goalState(1, baseline: nil) == .slipped)
    }
}
