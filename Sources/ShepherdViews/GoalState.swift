import Foundation
import ShepherdProtocol
import ShepherdRemote
import ShepherdUI

extension NativeGoal {
    public var cardState: SHGoalState {
        switch state {
        case .ready: .ready
        case .working: isResting ? .resting : .working
        case .checking: .checking
        case .met: .met
        case .paused: .paused
        case .needsYou: .needsYou
        }
    }

    /// The panel's header line: "Working, 6m 40s", "Resting, wakes in 12m", "Needs you".
    @MainActor public func statusLine(at date: Date = Date()) -> String {
        if let wakes = restingUntilDate { return "Resting, " + SHGoalChip.wakesText(at: wakes, now: date) }
        return cardState.spokenText(time: timeLabel(at: date))
    }
}
