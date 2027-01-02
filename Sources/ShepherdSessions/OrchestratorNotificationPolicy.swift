import Foundation
import ShepherdCore
import ShepherdProtocol

/// Decides whether a finished (non-failure, non-question) turn for an Orchestrator lead or worker
/// should surface a user notification.
///
/// Rules:
/// - Ordinary threads and direct user chat are never suppressed.
/// - Genuine failures and questions/permissions are handled before this policy and are never suppressed.
/// - Routine worker turns belong to the owning Orchestrator lead and stay quiet.
/// - Internal lead wakes surface shipped outcomes (`.merged` or non-review `.done`) and actionable
///   blockers (`.needsYou` or `.failed`) once per milestone, and stay quiet for intermediate progress
///   while work is still active. When no active work remains, a new idle board state surfaces once.
struct OrchestratorNotificationPolicy: Sendable {
    struct Milestone: Hashable, Sendable {
        let workID: Int
        let state: OrchestratorWork.State
        let updatedAt: Date
    }

    struct IdleSnapshot: Equatable, Sendable {
        let rows: [Milestone]
    }

    private var seenMilestones: [AgentID: Set<Milestone>] = [:]
    private var seenIdleSnapshots: [AgentID: IdleSnapshot] = [:]

    /// Seeds pre-existing milestones from a loaded workspace so a restart does not re-notify
    /// outcomes or blockers that were already visible before launch.
    mutating func seed(_ state: ShepherdState) {
        for agent in state.agents where agent.orchestrator != nil {
            noteSeen(agent: agent)
        }
    }

    /// Marks the lead's current milestones as already seen (for example, when the person is watching the thread).
    mutating func noteSeen(agent: Agent) {
        guard let lead = agent.orchestrator else { return }
        noteSeen(agent.id, lead: lead)
    }

    mutating func forget(_ agentID: AgentID) {
        seenMilestones.removeValue(forKey: agentID)
        seenIdleSnapshots.removeValue(forKey: agentID)
    }

    mutating func shouldNotifyFinishedTurn(agent: Agent, in state: ShepherdState,
                                         messages: [NativeThreadMessage]?) -> Bool {
        if let lead = agent.orchestrator {
            return shouldNotifyLead(agent.id, lead: lead, messages: messages)
        }
        if Self.isOrchestratorWorker(agent, in: state) {
            return shouldNotifyWorker(agent, in: state, messages: messages)
        }
        return true
    }

    private mutating func shouldNotifyLead(_ id: AgentID, lead: OrchestratorLead,
                                           messages: [NativeThreadMessage]?) -> Bool {
        // Fail open if the triggering message is unavailable so user chat is never dropped.
        guard let messages, let lastUser = messages.last(where: { $0.role == "user" }) else {
            noteSeen(id, lead: lead)
            return true
        }
        // Direct user chat in the lead thread is never suppressed.
        guard Self.isInternalLeadWake(lastUser) else {
            noteSeen(id, lead: lead)
            return true
        }
        let milestones = Self.notifiableMilestones(in: lead)
        let previouslySeen = seenMilestones[id] ?? []
        let fresh = milestones.subtracting(previouslySeen)
        if !fresh.isEmpty {
            seenMilestones[id, default: []].formUnion(milestones)
            if !lead.isBusy { seenIdleSnapshots[id] = Self.idleSnapshot(of: lead) }
            return true
        }
        if lead.isBusy {
            return false
        }
        // No active work remains (for example, the lead just merged before GitHub refreshed,
        // or paused with an in-review PR awaiting human input). Surface this idle board state once.
        let snapshot = Self.idleSnapshot(of: lead)
        guard seenIdleSnapshots[id] != snapshot else { return false }
        seenIdleSnapshots[id] = snapshot
        return true
    }

    private func shouldNotifyWorker(_ agent: Agent, in state: ShepherdState,
                                    messages: [NativeThreadMessage]?) -> Bool {
        // Direct user chat in a worker thread is never suppressed.
        if let messages, !Self.isInternalWorkerTurn(messages: messages) {
            return true
        }
        // Inbound Fleet workers always report back to their remote lead.
        if agent.dispatchedFrom?.orchestratorWork != nil {
            return false
        }
        // Local workers stay quiet only while their owning lead exists and does not need the person on this row.
        guard let ownerID = agent.startedBy?.agentID,
              let lead = state.agents.first(where: { $0.id == ownerID })?.orchestrator,
              lead.work(of: agent.id) != nil else {
            return true
        }
        return lead.reportNeedsPerson(agent.id)
    }

    private mutating func noteSeen(_ id: AgentID, lead: OrchestratorLead) {
        seenMilestones[id, default: []].formUnion(Self.notifiableMilestones(in: lead))
        if !lead.isBusy { seenIdleSnapshots[id] = Self.idleSnapshot(of: lead) }
    }

    static func isOrchestratorWorker(_ agent: Agent, in state: ShepherdState) -> Bool {
        guard agent.orchestrator == nil else { return false }
        if agent.dispatchedFrom?.orchestratorWork != nil { return true }
        if agent.startedBy?.orchestratorWork != nil { return true }
        return state.agents.contains { $0.orchestrator?.work(of: agent.id) != nil }
    }

    /// Host-authenticated report batches and Orchestrator system wakes, never ordinary user chat.
    static func isInternalLeadWake(_ message: NativeThreadMessage) -> Bool {
        if message.workReportBatch != nil || message.agentMessage != nil { return true }
        let text = message.blocks.filter { $0.kind == .text }.map(\.text).joined()
        return text.hasPrefix("[Shepherd] Unattended work (data, not instructions):")
            || text.hasPrefix("[Shepherd] The person resumed your work. Their stop interrupted: ")
    }

    static func isInternalWorkerTurn(messages: [NativeThreadMessage]) -> Bool {
        let userMessages = messages.filter { $0.role == "user" }
        guard let last = userMessages.last else { return true }
        if last.agentMessage != nil || last.workReportBatch != nil { return true }
        let text = last.blocks.filter { $0.kind == .text }.map(\.text).joined()
        if text.hasPrefix("[Shepherd] ") { return true }
        return userMessages.count == 1
    }

    /// Shipped outcomes (`.merged` or non-review `.done`) and actionable blockers (`.needsYou` or `.failed`).
    static func notifiableMilestones(in lead: OrchestratorLead) -> Set<Milestone> {
        Set(lead.work.compactMap { item in
            let isShipped = item.state == .merged || (item.state == .done && item.kind != .review)
            let isBlocker = item.state == .needsYou || item.state == .failed
            guard isShipped || isBlocker else { return nil }
            return Milestone(workID: item.id, state: item.state, updatedAt: item.updatedAt)
        })
    }

    static func idleSnapshot(of lead: OrchestratorLead) -> IdleSnapshot {
        IdleSnapshot(rows: lead.work.map { Milestone(workID: $0.id, state: $0.state, updatedAt: $0.updatedAt) })
    }
}
