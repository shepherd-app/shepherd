import Foundation
import Testing
@testable import ShepherdApp

/// When the composer, or the New thread page's Send, says "Starting…": only for a pi that is stuck, or, from an older host
/// that can't tell, slower than a normal start.
@Suite("Starting indicator")
struct StartingIndicatorTests {
    /// pi as Shepherd launches it serves a new thread about 0.7 s after it is asked for, and the first in a freshly started
    /// host about 1.5 s after (`HostStartTimingTests`, on the machine the start path was measured on): the wait is past both,
    /// so a normal start never says it is starting, whether or not the thread has anything to draw yet.
    @Test func aNormalStartIsOverBeforeAnyThreadSaysPiIsStarting() {
        let normalStart = Duration.milliseconds(700), firstInHost = Duration.milliseconds(1500)
        #expect(AppLayout.startingIndicatorDelay >= normalStart * 2)
        #expect(AppLayout.startingIndicatorDelay > firstInHost)
    }

    /// A host that tells a stuck start from a slow one is taken at its word: a slow start says nothing however long it takes,
    /// a stuck one says so at once. An older host's start is timed.
    @Test func aHostThatReportsStallsDecidesAlone() {
        #expect(!AppLayout.startingSaid(awaiting: true, stalled: false, hostReportsStalls: true, waitedPastDelay: true), "slow, still working")
        #expect(AppLayout.startingSaid(awaiting: true, stalled: true, hostReportsStalls: true, waitedPastDelay: false), "stuck")
        #expect(AppLayout.startingSaid(awaiting: true, stalled: false, hostReportsStalls: false, waitedPastDelay: true), "an older host, timed")
        #expect(!AppLayout.startingSaid(awaiting: true, stalled: false, hostReportsStalls: false, waitedPastDelay: false))
        #expect(!AppLayout.startingSaid(awaiting: false, stalled: true, hostReportsStalls: true, waitedPastDelay: true), "pi is up")
    }
}
