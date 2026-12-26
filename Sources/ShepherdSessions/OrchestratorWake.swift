import Foundation
import ShepherdCore
import ShepherdProtocol

/// A delivery receipt must match what we actually offered. Recheck on the server queue even on
/// the last connection retry: a user turn, held prompt, Stop or newer news takes precedence.
struct OrchestratorWake: Sendable {
    let news: [OrchestratorUpdate]
    let reminders: [OrchestratorWork]

    func matches(_ lead: OrchestratorLead) -> Bool {
        !lead.stopped && (news.isEmpty ? lead.awaitingAttention == reminders : news.allSatisfy(lead.updates.contains))
    }

    func allowed(on server: SessionServer, for id: AgentID) -> Bool {
        guard !server.drainingForUpdate, let agent = server.store.state.agents.first(where: { $0.id == id }),
              agent.canHearWork, let lead = agent.orchestrator, matches(lead) else { return false }
        guard let thread = server.rpcThread(forAgent: id) else { return true }
        return !thread.paused && !thread.stopRequested && thread.canRecoverCheckpoint()
    }
}

extension Agent {
    var canHearWork: Bool {
        (status == .idle || status == .done) && waitingOn == nil && keptQuestion == nil
            && harnessStopped != true && lastFailure == nil && goalWaitingOn == nil
    }
}

extension SessionServer {
    /// A long review with ongoing tool traffic isn't quiet. Don't count sleep as silence.
    func reviewerSilence(_ id: AgentID) async -> TimeInterval? {
        await withCheckedContinuation { done in
            queue.async { [self] in
                guard let thread = rpcThread(forAgent: id) else { done.resume(returning: nil); return }
                let last = max(thread.lastEventAwake, thread.parkEndedAt ?? thread.lastEventAwake)
                done.resume(returning: Double(last.duration(to: thread.awakeNow()).components.seconds))
            }
        }
    }
}

extension ThreadPullRequest {
    var orchestratorPull: OrchestratorPullRequest {
        .init(number: ref.number, url: ref.url, merged: state == .merged, head: headRefOid.isEmpty ? nil : headRefOid,
              checks: checks, availability: state == .draft ? .draft : state == .open ? .open : .closed)
    }
}
