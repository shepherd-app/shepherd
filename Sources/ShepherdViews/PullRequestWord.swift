import ShepherdProtocol
import ShepherdUI
import SwiftUI

/// A finished pull request says how it ended; an open one, its checks.
@MainActor public func pullRequestWord(_ pull: PullRequestSummary) -> (text: String, color: Color) {
    let (text, state): (String, AgentState) = switch (pull.state, pull.checks) {
    case (.merged, _): ("Merged", .done)
    case (.closed, _): ("Closed", .idle)
    case (_, .passed): ("Checks passed", .done)
    case (_, .failing): ("Checks failed", .failed)
    case (_, .running): ("Checks running", .running)
    case (.draft, .none): ("Draft", .idle)
    case (.open, .none): ("Open", .idle)
    }
    return (text, state.textColor)
}
