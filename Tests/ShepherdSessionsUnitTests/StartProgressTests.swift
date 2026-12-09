import Foundation
import Testing
@testable import ShepherdSessions

/// A pi that has not served is stuck (`native_stalled`) only when it does nothing; a slow one that works is not.
@Suite("Start progress")
struct StartProgressTests {
    let began = ContinuousClock.now

    /// `cpu` read at each of `seconds` after the start, one sample per entry; the last answer.
    func stalled(_ samples: [(seconds: Double, cpu: Int)], cpu unreadable: Bool = false) -> Bool {
        var progress = StartProgress(began: began)
        var answer = false
        for sample in samples {
            answer = progress.stalled(now: began + .milliseconds(Int(sample.seconds * 1000)),
                                      cpu: unreadable ? nil : .milliseconds(sample.cpu))
        }
        return answer
    }

    /// Reading a huge history takes seconds, all of them working: never stuck.
    @Test func aSlowStartThatWorksIsNotStuck() {
        let busy = stride(from: 0.0, through: 12, by: 0.25).map { (seconds: $0, cpu: Int($0 * 900)) }
        #expect(!stalled(busy))
    }

    /// A pi that sits still past the grace is stuck; it was not before it.
    @Test func aStartThatDoesNothingIsStuckOnlyPastTheGrace() {
        // Booting (busy) for 0.8 s, then idle.
        let idle = stride(from: 0.0, through: 6, by: 0.25).map { (seconds: $0, cpu: Int(min($0, 0.8) * 900)) }
        #expect(!stalled(Array(idle.prefix { $0.seconds < 3 })), "within the grace")
        #expect(stalled(idle))
    }

    /// Work picking up again ends it: the window only looks back so far.
    @Test func workAfterAStallEndsIt() {
        var samples = stride(from: 0.0, through: 6, by: 0.25).map { (seconds: $0, cpu: 500) }
        samples += stride(from: 6.25, through: 7, by: 0.25).map { (seconds: $0, cpu: 500 + Int(($0 - 6) * 900)) }
        #expect(!stalled(samples))
    }

    /// Polls far apart still read the CPU over a whole window, never over the gap since the start.
    @Test func aSinglePollPastTheGraceNeedsAWindowToJudge() {
        #expect(!stalled([(seconds: 10, cpu: 400)]), "nothing to compare with yet")
        #expect(stalled([(seconds: 10, cpu: 400), (seconds: 12, cpu: 401)]))
    }

    /// With no CPU to read, time alone says it: past the wait for a pi that never came.
    @Test func anUnreadableProcessIsJudgedByTime() {
        #expect(!stalled([(seconds: 4, cpu: 0)], cpu: true))
        #expect(stalled([(seconds: 5, cpu: 0)], cpu: true))
        #expect(!StartProgress.stalledWithoutPi(since: began, now: began + .seconds(4)))
        #expect(StartProgress.stalledWithoutPi(since: began, now: began + .seconds(5)))
    }

    /// The process's own CPU time reads, and grows as it works.
    @Test func readsAProcessesCPUTime() throws {
        let before = try #require(StartProgress.cpuTime(of: getpid()))
        var x = 0.0
        for i in 0..<3_000_000 { x += sqrt(Double(i)) }
        #expect(x > 0)
        let after = try #require(StartProgress.cpuTime(of: getpid()))
        #expect(after > before)
        #expect(StartProgress.cpuTime(of: -1) == nil)
    }
}
