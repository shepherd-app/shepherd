import Foundation
import Testing
@testable import ShepherdApp

/// When the composer says "Starting…": only for a pi slower than a normal start, and sooner
/// over a thread that has nothing to show.
@Suite("Starting indicator")
struct StartingIndicatorTests {
    @Test(arguments: [
        (false, AppLayout.startingIndicatorDelay, AppLayout.startingIndicatorDelay),
        (true, AppLayout.startingIndicatorDelay, AppLayout.blankStartingIndicatorDelay),
        (false, Duration.zero, Duration.zero),
        (true, Duration.zero, Duration.zero),
    ] as [(Bool, Duration, Duration)])
    func aBlankThreadIsExplainedSoonerThanOneThatDrawsSomething(blank: Bool, delay: Duration, expected: Duration) {
        #expect(Composer.startingDelay(blank: blank, delay: delay) == expected)
    }

}
