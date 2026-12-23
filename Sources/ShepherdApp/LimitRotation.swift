import Foundation
import ShepherdCore
import ShepherdRemote
import ShepherdSessions

/// A provider's limit on an agent's request, handled by the host (`HostStores.serveTurnErrors`): with rotation on and another saved account free, that account takes over,
/// the thread says so (`notice`), and the turn goes on with it (`continueAfterAccountSwitch`). Threads that hit the old account's
/// limit together all go on, each once per switch.
/// With no account to switch to, nothing happens here and the turn fails visibly.
@MainActor
struct LimitRotation {
    /// Weak: the server holds this in its `onAgentProviderError`.
    weak var server: SessionServer?
    let piAuth: PiAuthStore
    let notice: (AgentID, String) -> Void

    /// `SessionServer.onAgentProviderError`.
    func providerError(_ agentID: AgentID, provider: String, message: String) {
        guard PiAuthText.isLimit(message) else { return }
        Task {
            let switchedAt: TimeInterval
            switch await piAuth.limitHit(provider) {
            case .switched(let from, let to, let at):
                ShepherdLog.info("switched \(provider) to \(to): \(from) hit its limit")
                switchedAt = at
            case .alreadySwitched(let at, _):
                switchedAt = at
            case .unchanged:
                return
            }
            guard piAuth.claimContinuation(agentID, provider: provider, switchedAt: switchedAt) else { return }
            if let names = piAuth.switchNames(provider, at: switchedAt) { notice(agentID, PiAuthText.switched(provider, names)) }
            server?.continueAfterAccountSwitch(agentID)
        }
    }
}
