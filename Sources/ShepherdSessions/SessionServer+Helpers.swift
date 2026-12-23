import Foundation
import ShepherdCore
import os

/// A thread that ends its turn to wait for its background helpers isn't finished: its status says done,
/// but a one-shot watcher isn't removed, a loop step isn't judged and its run stays live until they end.
extension SessionServer {
    func setHelperGraceForTests(_ grace: DispatchTimeInterval) {
        queue.sync { helperGrace = grace }
    }

    /// Any thread: a helper of the agent's is unfinished, or ended too recently to have woken it.
    func isWaitingOnHelpers(_ agentID: AgentID) -> Bool {
        helperHolds.withLock { $0[agentID] != nil }
    }

    /// Server queue: the agent's helper rows changed. Ended helpers are held a little longer, since the
    /// report that wakes their parent follows them and the host isn't told whether one is coming.
    func noteHelpers(_ agentID: AgentID) {
        if let thread = rpcThread(forAgent: agentID), thread.session.isAlive, thread.hasUnfinishedSubagents {
            helperHolds.withLock { $0[agentID] = UUID() }
            return
        }
        guard isWaitingOnHelpers(agentID) else { return }
        let token = UUID()
        helperHolds.withLock { $0[agentID] = token }
        queue.asyncAfter(deadline: .now() + helperGrace) { [weak self] in
            guard let self, self.helperHolds.withLock({ $0[agentID] == token }) else { return }
            self.endHelperHold(agentID)
        }
    }

    /// Server queue: a thread taken over from the build before this one brings its helper rows, not its hold. Ended ones may
    /// have ended just before, so they get their grace too.
    func resumeHelperHold(_ agentID: AgentID) {
        guard rpcThread(forAgent: agentID)?.subagents.isEmpty == false else { return }
        helperHolds.withLock { $0[agentID] = UUID() }
        noteHelpers(agentID)
    }

    /// Server queue: nothing woke the agent, or it can't be woken: what waited for it goes on.
    func endHelperHold(_ agentID: AgentID) {
        guard helperHolds.withLock({ $0.removeValue(forKey: agentID) }) != nil else { return }
        settleHeldLoopStep(agentID)
        // A step run here for another Mac's loop held its result back.
        if fleet?.dispatch.inboundLoopStep(of: agentID) != nil, rpcThread(forAgent: agentID)?.running != true,
           store.state.agents.first(where: { $0.id == agentID })?.status == .done {
            fleet?.dispatch.agentStatusChanged(agentID, .done)
        }
        scheduleAutomationCleanup(agentID: agentID)
    }
}
