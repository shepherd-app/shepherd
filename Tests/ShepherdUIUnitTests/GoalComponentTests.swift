import SwiftUI
import Testing
@testable import ShepherdUI

@Suite("Goal components")
struct GoalComponentTests {
    @Test(arguments: [
        (SHGoalState.ready, false, false, false),
        (.working, true, false, false),
        (.resting, true, false, true),
        (.checking, true, false, false),
        (.met, false, false, false),
        (.paused, false, true, false),
        (.needsYou, false, true, false),
    ])
    func theGoalOffersOnlyActionsThatItsStateCanTake(state: SHGoalState, pause: Bool, resume: Bool, wake: Bool) {
        #expect(state.offersPause == pause)
        #expect(state.offersResume == resume)
        #expect(state.offersWake == wake)
    }

    @Test(arguments: [
        (SHGoalState.working, "6m 40s", "Working, 6m 40s"),
        (.checking, "6m 40s", "Checking, 6m 40s"),
        (.met, "47m 47s", "Met, 47m 47s"),
        (.paused, "6m 40s", "Paused, 6m 40s"),
        (.needsYou, "6m 40s", "Needs you"),
        (.ready, "0m 0s", "Ready"),
        (.working, "", "Working"),
    ])
    func theStatusLineSaysTheStateAndItsTimeExceptWhenItNeedsYouOrIsReady(state: SHGoalState, time: String, expected: String) {
        #expect(state.spokenText(time: time) == expected)
    }

    @Test(arguments: [(720.0, "wakes in 12m"), (61, "wakes in 2m"), (3900, "wakes in 1h 5m"), (0, "waking"), (-5, "waking")])
    func aRestingGoalCountsDownToItsWake(seconds: Double, expected: String) {
        let now = Date(timeIntervalSince1970: 1_000)
        #expect(SHGoalChip.wakesText(at: now.addingTimeInterval(seconds), now: now) == expected)
    }

    @MainActor @Test func onlyAStateThatNeedsThePersonTakesTheAttentionColor() {
        #expect(SHGoalState.needsYou.color == Color.sh.lanternText)
        #expect(SHGoalState.needsYou.color == AgentState.attention.textColor)
    }

    @Test func needsYouTextMeetsContrastInBothAppearances() {
        for variant in Variant.all {
            #expect(variant.contrast(\.lanternText, on: \.lanternTint, over: \.bgRaised) >= 4.5)
        }
    }

    @Test func theTouchChipKeepsAFullHitTargetWithoutEnlargingItsChrome() {
        #expect(SHGoalSize.touch.hitTarget >= 44, "a touch target is at least 44pt")
        #expect(SHGoalSize.touch.chipHeight < SHGoalSize.touch.hitTarget)
        #expect(SHGoalSize.desktop.hitTarget >= SHGoalSize.desktop.chipHeight, "a chip's hit target covers it")
    }

    @Test(arguments: [(0.0, "0m 0s"), (9, "0m 9s"), (400, "6m 40s"), (3600, "1h 0m"), (3661, "1h 1m")])
    func localClocksKeepTheNativeGoalTimeFormat(seconds: Double, expected: String) {
        #expect(SHGoalTime.text(seconds) == expected)
    }

    @MainActor @Test func onlyStatesWithNewsTakeAColor() {
        #expect(SHGoalState.met.color == AgentState.done.textColor)
        #expect(SHGoalState.working.color == AgentState.running.textColor)
        for state in [SHGoalState.ready, .resting, .paused] { #expect(state.color == Color.sh.textSecondary) }
    }
}
