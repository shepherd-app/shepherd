import Foundation
import ShepherdCore

/// What the policy says about one gated call, and the words the agent hears when it is refused.
/// Internal server policy controls access, without approval dialogs or a Settings permission row.
/// Listing and waiting are not gated.
public enum AgentMessageGate {
    public enum Verdict: Equatable, Sendable {
        case perform
        case refuse(code: String, message: String)
    }

    public static let offMessage = "The user has turned agent-to-agent messages off. Don't message, steer, interrupt, read or start other agents; tell the user if you need something from another thread."
    public static let unattendedMessage = "An automation run can't act on other agents unless the user set Agent-to-agent messages to Always allow. Use notify instead."

    /// Apply the access policy. Deleting another agent follows it too, without confirmation.
    public static func verdict(policy: AgentMessagePolicy, senderIsAutomation: Bool) -> Verdict {
        switch policy {
        case .never:
            return .refuse(code: "not_allowed", message: offMessage)
        case .always:
            return .perform
        case .ask:
            if senderIsAutomation { return .refuse(code: "not_allowed", message: unattendedMessage) }
            return .perform
        }
    }
}
